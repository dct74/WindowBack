import AppKit
import ServiceManagement
import WindowBackCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let watcher = DisplayWatcher()
    private let axEventWatcher = AXEventWatcher()
    private var lastWindowEventAt: Date?
    private var lastWindowEventPid: Int32 = 0
    private var lastSnapshot: [WindowSample] = []
    private var lastSnapshotAt: Date?
    private var lastEvent: DisplayEvent?
    private var burstSeq = 0
    private var burstWork: [DispatchWorkItem] = []
    /// 全新安装时 UserDefaults 里没有这个键，`bool(forKey:)` 会返回 false，和 README 的"默认开启"相反。
    /// 只有用户显式关过（键存在且为 false）才关。
    private var autoFix = UserDefaults.standard.object(forKey: "autoFix") as? Bool ?? true
    /// 采样专用串行队列：某个 App 的 AX 卡住时单次调用要数秒，放主队列会把菜单栏冻住。
    private let samplingQueue = DispatchQueue(label: "dev.dct74.windowback.sampling")
    private var samplingInFlight = false
    private var samplingStartedAt = Date.distantPast
    private var stallReported = false
    private var skippedSampling = 0
    /// 已排但还没跑的 rescue 趟次（时间戳用于清理），`applicationWillTerminate` 里统一取消。
    private var rescueWork: [(Date, DispatchWorkItem)] = []
    /// 每个 reason 上次排程的时间：显示模式抖动时同一来源会连着排好几趟，1 秒内只放第一趟过。
    private var lastRescueSchedule: [String: Date] = [:]
    private var suppressedRescues = 0
    private let burstDelays: [TimeInterval] = [0.05, 0.35, 0.8, 1.5, 2.5, 4.0, 7.0, 12.0]
    private let globalHotkey = GlobalHotkey()
    private var hotkeyAvailable = false
    private var wasLocked = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let menuBarIcon = NSImage(named: "MenuBarIcon") {
            menuBarIcon.isTemplate = true
            statusItem.button?.image = menuBarIcon
        } else {
            statusItem.button?.image = NSImage(systemSymbolName: "rectangle.on.rectangle",
                                               accessibilityDescription: "WindowBack")
            statusItem.button?.image?.isTemplate = true
        }
        buildMenu()

        Logger.shared.note("launch", [
            "axTrusted": WindowSampler.axTrusted,
            "screens": DisplayQuery.screens().count,
            "autoFix": autoFix,
            "log": Logger.shared.path
        ])
        sampleOffMain(screens: DisplayQuery.screens(), reason: "launch") { [weak self] output in
            guard let self else { return }
            self.lastSnapshot = output.samples
            self.lastSnapshotAt = Date()
            Logger.shared.snapshot(output.samples, trigger: "launch", seq: 0,
                                   droppedOffscreen: output.droppedOffscreen)
            self.refreshMenuTitle()
        }

        watcher.onEvent = { [weak self] event in self?.handle(event) }
        watcher.start()

        axEventWatcher.onEvent = { [weak self] pid, notification in
            self?.handleWindowEvent(pid: pid, notification: notification)
        }
        axEventWatcher.start()

        hotkeyAvailable = globalHotkey.register { [weak self] in self?.toggleIconVisibility() }
        if !hotkeyAvailable {
            // 没有快捷键就绝不能把图标藏起来，否则没有入口可以叫回来。
            Logger.shared.note("global hotkey registration failed", ["hotkey": GlobalHotkey.displayName])
        }

        // 亮屏 / 解锁：熄屏状态下拔了外屏，这两条是唯一可靠的回收时机。
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(screensDidWake),
                              name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(systemDidWake),
                              name: NSWorkspace.didWakeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(screenDidUnlock),
            name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)

        wasLocked = ScreenState.isLocked
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let locked = ScreenState.isLocked
            if self.wasLocked && !locked { self.screenDidUnlock() }
            self.wasLocked = locked
        }

        // 兜底采样：事件之外的漂移（App 自己回写 frame、延迟生效）也能落盘。
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.periodicSample() }
        Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            guard let self else { return }
            Logger.shared.note("heartbeat", ["screens": DisplayQuery.screens().count, "autoFix": self.autoFix])
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        watcher.stop()
        axEventWatcher.stop()
        burstWork.forEach { $0.cancel() }
        rescueWork.forEach { $0.1.cancel() }
        rescueWork.removeAll()
        Logger.shared.note("terminate")
    }

    // MARK: - 事件

    private func handle(_ event: DisplayEvent) {
        lastEvent = event
        let ghosts = lastSnapshot.filter { $0.offscreen }

        if event.timedOut {
            // 所有屏都不可用的过渡态持续到上限，DisplayWatcher 放弃了这一轮：留痕，别让事件无声消失。
            Logger.shared.note("display settle timed out: no screen after retries", ["source": event.source])
        }

        // 睡眠/唤醒也会触发回调，这里只记录、不跑 burst，避免日志噪音。
        Logger.shared.displayEvent(event, extra: [
            "lastSnapshotAge": lastSnapshotAt.map { Date().timeIntervalSince($0) } ?? -1,
            "offscreenBefore": ghosts.map { "\($0.app)/\($0.title)" }
        ])

        guard event.topologyChanged else {
            refreshMenuTitle()
            return
        }

        // 先补一条"变化前的已知状态"，再开始密集采样。
        if !lastSnapshot.isEmpty {
            Logger.shared.snapshot(lastSnapshot, trigger: "pre-event",
                                   seq: burstSeq, note: "captured \(lastSnapshotAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0)ms before")
        }
        burst(reason: event.source)
        refreshMenuTitle()

        scheduleRescue(reason: "display(\(event.source))", delays: [0.4, 1.2, 3.0])
    }

    // MARK: - 亮屏 / 解锁触发

    @objc private func screensDidWake() {
        scheduleRescue(reason: "screensDidWake", delays: [0.15, 0.6, 1.5, 4.0])
    }

    @objc private func systemDidWake() {
        scheduleRescue(reason: "systemWake", delays: [0.5, 1.5, 4.0])
    }

    @objc private func screenDidUnlock() {
        scheduleRescue(reason: "unlock", delays: [0.1, 0.4, 1.2, 3.5])
    }

    private func scheduleRescue(reason: String, delays: [TimeInterval]) {
        // DistributedNotificationCenter 的投递线程没有明确承诺，这里强制回主队列。
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.scheduleRescue(reason: reason, delays: delays) }
            return
        }
        guard autoFix else { return }
        let now = Date()
        // 显示模式抖动时（日志里见过 4 分钟切 18 次）同一来源会反复排程，多趟叠着跑。
        // 同一 reason 1 秒内只排第一趟，其余丢弃并计数；跳过的趟次合并成一条日志。
        if let last = lastRescueSchedule[reason], now.timeIntervalSince(last) < 1.0 {
            suppressedRescues += 1
            return
        }
        lastRescueSchedule[reason] = now
        if suppressedRescues > 0 {
            Logger.shared.note("rescue schedule suppressed", ["count": suppressedRescues, "reason": reason])
            suppressedRescues = 0
        }
        // 清理已跑完的趟次：不能靠 work.notify 自持有（闭包强引用 work 会成环）。
        rescueWork.removeAll { now.timeIntervalSince($0.0) > 30 }
        for delay in delays {
            let work = DispatchWorkItem { [weak self] in self?.rescuePass(reason: reason) }
            rescueWork.append((now, work))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    /// 幂等：只处理当时确实出界的窗口，没有就什么都不做。
    /// 故意不查 `ScreenState.isLocked`：合盖再开盖那一刻屏幕正是锁着的，
    /// 加了锁屏闸门，拔外屏后归位这个核心场景就永远轮不到。只有 60s 周期采样在锁屏时跳过。
    private func rescuePass(reason: String) {
        guard autoFix, WindowSampler.axTrusted else { return }
        let screens = DisplayQuery.screens()
        guard screens.contains(where: { !$0.isAsleep }) else { return }
        sampleOffMain(screens: screens, reason: "rescuePass(\(reason))",
                      rescue: RescueParams(reason: reason, aggressive: true)) { [weak self] output in
            guard let self else { return }
            guard !output.fixed.isEmpty else { return }
            Logger.shared.note("rescue pass", ["reason": reason, "fixed": output.fixed])
            self.lastSnapshot = output.samples
            self.lastSnapshotAt = Date()
            self.refreshMenuTitle()
        }
    }

    private var lastOffscreenSignature = ""

    /// 只在"屏外窗口集合变化"时写盘，避免每分钟一条噪音。
    private func periodicSample() {
        guard !ScreenState.isLocked else { return }
        let screens = DisplayQuery.screens()
        let rescue = autoFix && WindowSampler.axTrusted
        sampleOffMain(screens: screens, reason: "periodic",
                      rescue: rescue ? RescueParams(reason: "periodic", aggressive: false) : nil) { [weak self] output in
            guard let self else { return }
            let offscreen = output.samples.filter { $0.visibleRatio < 0.999 && !$0.minimized }
            let signature = offscreen.map { "\($0.pid)/\($0.title)/\(Int($0.frame.minX)),\(Int($0.frame.minY))" }
                .sorted().joined(separator: ",")
            self.lastSnapshot = output.samples
            self.lastSnapshotAt = Date()
            if signature != self.lastOffscreenSignature {
                self.lastOffscreenSignature = signature
                Logger.shared.snapshot(output.samples, trigger: "periodic", seq: 0,
                                       note: "partially-off set changed: \(offscreen.count) window(s)",
                                       droppedOffscreen: output.droppedOffscreen)
            }
            let broken = output.samples.filter { Geometry.isHardBroken($0.frame, in: screens) }
            if rescue, !broken.isEmpty {
                Logger.shared.note("periodic rescue", ["broken": broken.count, "fixed": output.fixed])
            }
            self.refreshMenuTitle()
        }
    }

    private func burst(reason: String) {
        burstWork.forEach { $0.cancel() }
        burstWork.removeAll()
        burstSeq += 1
        let seq = burstSeq
        for (index, delay) in burstDelays.enumerated() {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.sampleOffMain(screens: DisplayQuery.screens(), reason: "burst") { output in
                    Logger.shared.snapshot(output.samples, trigger: "burst", seq: seq,
                                           note: "step \(index + 1)/\(self.burstDelays.count) after \(reason)",
                                           droppedOffscreen: output.droppedOffscreen)
                    self.lastSnapshot = output.samples
                    self.lastSnapshotAt = Date()
                    self.refreshMenuTitle()
                }
            }
            burstWork.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    // MARK: - 采样

    /// 一次后台采样 + 可选归位的产出。`screens` 在主队列算好后作为参数传进后台（NSScreen 主线程限定）。
    private struct SamplingOutput {
        let samples: [WindowSample]
        let fixed: [[String: Any]]
        /// 采不到 AX 元素、且完全屏外的 CG 窗口摘要：只落盘用，不进 `lastSnapshot`。
        let droppedOffscreen: [String]
        /// 500×500 系统占位窗口数量，只落盘用。
        let placeholderCount: Int
    }

    /// 归位参数。挑哪些窗口由 `Rescue.run` 自己按 aggressive 决定，不需要调用方再传 select。
    private struct RescueParams {
        let reason: String
        let aggressive: Bool
    }

    /// 采样统一入口。主队列只碰 AppKit（`screens`、菜单、Logger），
    /// CG/AX 读写与 `setFrame` 全在 `samplingQueue`。
    /// 同一时刻只允许一趟在飞，后来的请求直接跳过——否则异步化之后多趟 rescue 会叠着堵队列。
    private func sampleOffMain(screens: [ScreenArea], reason: String, only pid: Int32? = nil,
                              rescue params: RescueParams? = nil,
                              then apply: @escaping (SamplingOutput) -> Void) {
        guard !samplingInFlight else {
            skippedSampling += 1
            // 采样卡在无响应 App 上时（最坏几十秒），队列里的请求全被跳过，
            // 而"跳过"的日志写在完成回调里——不塌出来就永远等不到。这里按超时主动留痕。
            let stalled = Date().timeIntervalSince(samplingStartedAt)
            if stalled > 20, !stallReported {
                stallReported = true
                Logger.shared.note("sampling stalled: one sample still running",
                                   ["seconds": Int(stalled), "reason": reason])
            }
            // 手动动作撞上在飞的采样时，必须给用户一个反馈，不能"点了没反应"。
            if reason == "manual" || reason == "rescueAll(manual)" {
                statusItem?.button?.toolTip = L("Sampling in progress, try again")
            }
            return
        }
        samplingInFlight = true
        samplingStartedAt = Date()
        stallReported = false
        samplingQueue.async { [weak self] in
            let output = pid.map { WindowSampler.sample(pid: $0, screens: screens) }
                ?? WindowSampler.sample(screens: screens)
            let samples = output.windows
            var fixed: [[String: Any]] = []
            if let params {
                fixed = Rescue.run(samples: samples, screens: screens,
                                   reason: params.reason, aggressive: params.aggressive)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.samplingInFlight = false
                // 跳过的请求合并成一条，不刷屏。
                if self.skippedSampling > 0 {
                    Logger.shared.note("sampling skipped: one already in flight",
                                       ["skippedCount": self.skippedSampling, "runningReason": reason])
                    self.skippedSampling = 0
                }
                apply(SamplingOutput(samples: samples, fixed: fixed,
                                     droppedOffscreen: output.droppedOffscreen,
                                     placeholderCount: output.placeholderCount))
            }
        }
    }

    // MARK: - 归位

    private func rescueAll(automatic: Bool, then apply: @escaping (Int) -> Void) {
        guard WindowSampler.axTrusted else {
            Logger.shared.note("rescue skipped: no accessibility permission", ["automatic": automatic])
            apply(0)
            return
        }
        let screens = DisplayQuery.screens()
        guard !screens.isEmpty else { apply(0); return }
        sampleOffMain(screens: screens, reason: automatic ? "rescueAll" : "rescueAll(manual)",
                      rescue: RescueParams(reason: automatic ? "display" : "manual", aggressive: true)) { [weak self] output in
            guard let self else { return }
            let broken = output.samples.filter { Geometry.isHardBroken($0.frame, in: screens) }.count
            Logger.shared.note("rescue", [
                "automatic": automatic,
                "examined": output.samples.count,
                "broken": broken,
                "fixed": output.fixed
            ])
            self.lastSnapshot = output.samples
            self.lastSnapshotAt = Date()
            self.refreshMenuTitle()
            apply(output.fixed.count)
        }
    }

    /// 窗口事件（取消最小化 / 新窗口）：等窗口落定再检查，硬伤就拉回来。
    private func handleWindowEvent(pid: Int32, notification: String) {
        guard autoFix, WindowSampler.axTrusted else { return }
        let now = Date()
        if pid == lastWindowEventPid, let last = lastWindowEventAt, now.timeIntervalSince(last) < 1.0 { return }
        lastWindowEventPid = pid
        lastWindowEventAt = now
        // 先抢一个快照（窗口刚显形就修，用户看不到跳动），再补一次防止被 App 回写。
        for delay in [0.2, 0.8] as [TimeInterval] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.fixWindows(of: pid, reason: notification)
            }
        }
    }

    private func fixWindows(of pid: Int32, reason: String) {
        let screens = DisplayQuery.screens()
        guard !screens.isEmpty else { return }
        sampleOffMain(screens: screens, reason: "windowEvent(\(reason))", only: pid,
                      rescue: RescueParams(reason: "windowEvent(\(reason))", aggressive: true)) { [weak self] output in
            guard let self else { return }
            let broken = output.samples.filter { Geometry.isPartiallyOff($0.frame, in: screens) }
            guard !broken.isEmpty else { return }
            Logger.shared.note("window event", [
                "pid": Int(pid), "notification": reason,
                "broken": broken.count, "fixed": output.fixed
            ])
            // 窗口刚被挪过，重采一张全量表，菜单上的"屏外 N"才是新的。
            self.sampleOffMain(screens: DisplayQuery.screens(), reason: "windowEvent-refresh") { refreshed in
                self.lastSnapshot = refreshed.samples
                self.lastSnapshotAt = Date()
                self.refreshMenuTitle()
            }
        }
    }

    // MARK: - 菜单

    private func buildMenu() {
        let menu = NSMenu()
        // 默认 autoenablesItems = true 会无视 isEnabled（只要 target 响应 action 就启用），
        // 那样"没授权就禁用"和"没热键就禁用隐藏入口"都失效。
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
        rebuild(menu)
    }

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()

        let status = NSMenuItem(title: statusText(), action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)

        if !WindowSampler.axTrusted {
            menu.addItem(item(L("Grant Accessibility…"), #selector(requestTrust)))
        }
        menu.addItem(.separator())

        menu.addItem(item(L("Sample Now"), #selector(sampleNow)))
        let rescueItem = item(L("Recover Windows"), #selector(rescueNow))
        rescueItem.isEnabled = WindowSampler.axTrusted
        menu.addItem(rescueItem)

        let auto = item(L("Auto-Recover"), #selector(toggleAutoFix))
        auto.state = autoFix ? .on : .off
        menu.addItem(auto)

        // keyEquivalent 用系统列显示快捷键；真正生效靠全局热键，菜单里的只是提示。
        let toggleIconItem = item(L("Hide Menu Bar Icon"), #selector(toggleIcon))
        toggleIconItem.keyEquivalent = "w"
        toggleIconItem.keyEquivalentModifierMask = [.control, .option, .command]
        toggleIconItem.isEnabled = hotkeyAvailable
        menu.addItem(toggleIconItem)
        menu.addItem(.separator())

        let login = item(L("Launch at Login"), #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(item(L("Open Log"), #selector(openLog)))
        menu.addItem(.separator())
        menu.addItem(item(L("Quit"), #selector(quit)))
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        menuItem.target = self
        return menuItem
    }

    private func statusText() -> String {
        let screens = DisplayQuery.screens()
        guard !screens.isEmpty else { return L("No displays") }
        // 计数必须和 rescue 用同一个判据（硬伤 = 几乎看不见或标题栏够不着），
        // 否则会出现"待收 0 但点一下却动了窗口"。重启后 lastSnapshot 为空时自然是 0；
        // 拿不到屏（过渡态）时也报 0：那时所有窗口都会被算成硬伤，但 rescue 根本不会动。
        // 两个数对应两种动作：硬伤是自动归位会处理的，出界是手动"收回所有出界窗口"会处理的。
        let pending = lastSnapshot.filter { Geometry.isHardBroken($0.frame, in: screens) }
        let outside = lastSnapshot.filter { Geometry.isPartiallyOff($0.frame, in: screens) }
        // 尺寸本身是数字，两种语言等长；只在"多一块屏"时加后缀，避免状态行被撑宽。
        func size(_ screen: ScreenArea) -> String { "\(Int(screen.frame.width))×\(Int(screen.frame.height))" }
        let builtin = screens.first { $0.isBuiltin }
        let display = builtin.map(size) ?? screens.map(size).joined(separator: "+")
        let extra = screens.count - 1
        let suffix = extra > 0 ? " " + String(format: L("+%d ext"), extra) : ""
        return "\(display)\(suffix) · \(L("broken")) \(pending.count) · \(L("off")) \(outside.count)"
    }

    private func refreshMenuTitle() {
        statusItem.button?.toolTip = statusText()
        if let menu = statusItem.menu { rebuild(menu) }
    }

    @objc private func sampleNow() {
        sampleOffMain(screens: DisplayQuery.screens(), reason: "manual") { [weak self] output in
            guard let self else { return }
            self.lastSnapshot = output.samples
            self.lastSnapshotAt = Date()
            Logger.shared.snapshot(output.samples, trigger: "manual", seq: 0,
                                   droppedOffscreen: output.droppedOffscreen)
            self.refreshMenuTitle()
        }
    }

    @objc private func rescueNow() {
        rescueAll(automatic: false) { [weak self] count in
            self?.statusItem.button?.toolTip = String(format: L("Recovered %d windows"), count)
        }
    }

    @objc private func toggleAutoFix() {
        autoFix.toggle()
        UserDefaults.standard.set(autoFix, forKey: "autoFix")
        Logger.shared.note("autoFix", ["enabled": autoFix])
        refreshMenuTitle()
    }

    @objc private func requestTrust() {
        WindowSampler.requestAXTrust()
        Logger.shared.note("requested accessibility permission")
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            Logger.shared.note("login item", ["status": SMAppService.mainApp.status.rawValue])
        } catch {
            Logger.shared.note("login item failed", ["error": error.localizedDescription])
            let alert = NSAlert()
            alert.messageText = L("Couldn't enable launch at login")
            alert.informativeText = String(format: L("Put WindowBack.app in /Applications and try again, or add it manually in System Settings → General → Login Items.\n\n%@\n"), error.localizedDescription)
            alert.runModal()
        }
        refreshMenuTitle()
    }

    /// 隐藏后菜单栏就没有入口了，只能靠同一个快捷键切回来。
    private var lastToggleAt = Date.distantPast

    private func toggleIconVisibility() {
        guard let statusItem else { return }
        // 菜单打开时按快捷键会同时触发菜单项和全局热键，节流避免连续两次抵消。
        let now = Date()
        guard now.timeIntervalSince(lastToggleAt) > 0.3 else { return }
        lastToggleAt = now
        statusItem.isVisible.toggle()
        Logger.shared.note(statusItem.isVisible ? "menu bar icon shown" : "menu bar icon hidden",
                           ["hotkey": GlobalHotkey.displayName])
        if statusItem.isVisible { refreshMenuTitle() }
    }

    @objc private func toggleIcon() {
        toggleIconVisibility()
    }

    @objc private func openLog() {
        NSWorkspace.shared.selectFile(Logger.shared.path, inFileViewerRootedAtPath: "")
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuild(menu)
    }
}
