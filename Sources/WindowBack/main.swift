import AppKit
import ServiceManagement
import WindowBackCore

let app = NSApplication.shared

// 安装脚本用：--register-login 注册开机启动后立即退出。
if CommandLine.arguments.contains("--register-login") {
    do {
        try SMAppService.mainApp.register()
        print("registered: \(SMAppService.mainApp.status.rawValue)")
    } catch {
        print("register failed: \(error.localizedDescription)")
    }
    if CommandLine.arguments.contains("--unregister-login") {
        try? SMAppService.mainApp.unregister()
        print("unregistered: \(SMAppService.mainApp.status.rawValue)")
    }
    exit(0)
}

if CommandLine.arguments.contains("--unregister-login") {
    try? SMAppService.mainApp.unregister()
    print("unregistered: \(SMAppService.mainApp.status.rawValue)")
    exit(0)
}

// 自检 App 目标自己的逻辑（merge / Logger 轮转），失败以非零码退出。
if CommandLine.arguments.contains("--selftest") {
    exit(SelfTest.run())
}

// 调试用：--rescue-now 采一次、修一次、打印结果、退出（不启动菜单栏）。
if CommandLine.arguments.contains("--rescue-now") || CommandLine.arguments.contains("--dump") {
    let screens = DisplayQuery.screens()
    let output = WindowSampler.sample(screens: screens)
    let samples = output.windows
    let broken = samples.filter { Geometry.isHardBroken($0.frame, in: screens) }
    if CommandLine.arguments.contains("--dump") {
        for window in samples {
            print("\(window.source) \(window.app) / \(window.title) \(Int(window.frame.width))x\(Int(window.frame.height))"
                  + "@\(Int(window.frame.minX)),\(Int(window.frame.minY)) vis=\(String(format: "%.2f", window.visibleRatio))"
                  + " min=\(window.minimized) hard=\(Geometry.isHardBroken(window.frame, in: screens))"
                  + " off=\(Geometry.isPartiallyOff(window.frame, in: screens))")
        }
        for dropped in output.droppedOffscreen {
            print("dropped(cg-only offscreen) \(dropped)")
        }
        if !WindowSampler.axTrusted {
            // 可执行文件自己的 TCC 记录跟 /Applications 里的 App 是两条，不能拿来判断采样是否健康。
            print("note: axTrusted=false 是当前 CLI 可执行文件自身的辅助功能授权，不代表 App 状态；"
                  + "要验证 App 请运行 /Applications/WindowBack.app 后看菜单。")
        }
    }
    print("screens=\(screens.count) windows=\(samples.count) broken=\(broken.count) axTrusted=\(WindowSampler.axTrusted)"
          + " droppedOffscreen=\(output.droppedOffscreen.count) placeholders=\(output.placeholderCount)")
    // --dump 只读；--rescue-now 才动手。
    if !CommandLine.arguments.contains("--dump") {
        let fixed = Rescue.run(samples: samples, screens: screens, reason: "cli", aggressive: true)
        for entry in fixed { print("fixed: \(entry)") }
    }
    exit(0)
}

let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
