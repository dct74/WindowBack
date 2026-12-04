import AppKit
import CoreGraphics
import WindowBackCore

/// 屏幕拓扑变化事件（已防抖、已排除睡眠唤醒造成的假变化）。
struct DisplayEvent {
    var source: String
    var flags: [String]
    var previous: [ScreenArea]
    var current: [ScreenArea]
    var topologyChanged: Bool
    var nowBuiltinOnly: Bool
    /// 所有屏都不可用的过渡态撑到了重试上限：这一轮放弃，`current` 为空，只为留痕。
    var timedOut: Bool = false
}

final class DisplayWatcher {
    var onEvent: ((DisplayEvent) -> Void)?

    private var previous: [ScreenArea]
    private var pendingFlags: Set<String> = []
    private var pendingSources: Set<String> = []
    private var debounce: DispatchWorkItem?
    private let debounceInterval: TimeInterval = 0.25
    /// 拿不到任何屏时 0.4s 一轮，最多重试 10 次（≈4s）后放弃：显示器真的全拔了，不该无限自循环。
    private let emptySettleInterval: TimeInterval = 0.4
    private let maxEmptySettleAttempts = 10
    private var emptySettleAttempts = 0
    private var registered = false

    init() {
        previous = DisplayQuery.screens()
    }

    func start() {
        guard !registered else { return }
        registered = true
        CGDisplayRegisterReconfigurationCallback(DisplayWatcher.reconfigCallback, Unmanaged.passUnretained(self).toOpaque())

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.note(flags: ["appkitNotification"], source: "appkit")
        }
    }

    func stop() {
        guard registered else { return }
        registered = false
        CGDisplayRemoveReconfigurationCallback(DisplayWatcher.reconfigCallback, Unmanaged.passUnretained(self).toOpaque())
    }

    private func note(flags: [String], source: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingFlags.formUnion(flags)
            self.pendingSources.insert(source)
            // 新的一轮事件，重试计数从头算。
            self.emptySettleAttempts = 0
            self.debounce?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.settle() }
            self.debounce = work
            DispatchQueue.main.asyncAfter(deadline: .now() + self.debounceInterval, execute: work)
        }
    }

    /// 回调里拿到的显示器列表可能是过渡态（0 个屏 / 少一个屏），
    /// 所以等 0.45s 稳定后再取一次，并和上一次稳定拓扑比较。
    private func settle() {
        let current = DisplayQuery.screens()
        guard !current.isEmpty else {
            emptySettleAttempts += 1
            guard emptySettleAttempts <= maxEmptySettleAttempts else {
                // 4s 都拿不到屏幕：放弃这一轮，抛一条 timedOut 事件让调用方记日志。
                let event = DisplayEvent(
                    source: pendingSources.sorted().joined(separator: "+"),
                    flags: pendingFlags.sorted(),
                    previous: previous,
                    current: [],
                    topologyChanged: false,
                    nowBuiltinOnly: false,
                    timedOut: true
                )
                emptySettleAttempts = 0
                pendingFlags.removeAll()
                pendingSources.removeAll()
                onEvent?(event)
                return
            }
            // 过渡态，再等一轮
            let work = DispatchWorkItem { [weak self] in self?.settle() }
            debounce = work
            DispatchQueue.main.asyncAfter(deadline: .now() + emptySettleInterval, execute: work)
            return
        }
        emptySettleAttempts = 0
        let previousSignature = DisplayQuery.signature(previous)
        let currentSignature = DisplayQuery.signature(current)
        let topologyChanged = previousSignature != currentSignature
        let event = DisplayEvent(
            source: pendingSources.sorted().joined(separator: "+"),
            flags: pendingFlags.sorted(),
            previous: previous,
            current: current,
            topologyChanged: topologyChanged,
            nowBuiltinOnly: current.allSatisfy { $0.isBuiltin } && !previous.allSatisfy { $0.isBuiltin }
        )
        pendingFlags.removeAll()
        pendingSources.removeAll()
        if topologyChanged { previous = current }
        onEvent?(event)
    }

    private static let reconfigCallback: CGDisplayReconfigurationCallBack = { _, flags, context in
        guard let context else { return }
        let watcher = Unmanaged<DisplayWatcher>.fromOpaque(context).takeUnretainedValue()
        watcher.note(flags: DisplayWatcher.describe(flags), source: "cg")
    }

    private static func describe(_ flags: CGDisplayChangeSummaryFlags) -> [String] {
        var out: [String] = []
        let map: [(CGDisplayChangeSummaryFlags, String)] = [
            (.beginConfigurationFlag, "beginConfiguration"),
            (.addFlag, "add"),
            (.removeFlag, "remove"),
            (.enabledFlag, "enabled"),
            (.disabledFlag, "disabled"),
            (.mirrorFlag, "mirror"),
            (.movedFlag, "moved"),
            (.setMainFlag, "setMain"),
            (.setModeFlag, "setMode"),
            (.desktopShapeChangedFlag, "shapeChanged")
        ]
        for (flag, name) in map where flags.contains(flag) { out.append(name) }
        return out
    }
}
