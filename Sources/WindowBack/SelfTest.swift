import CoreGraphics
import Foundation
import WindowBackCore

/// `WindowBack --selftest`：在进程内断言 App 目标自己的逻辑（`merge` / `Logger` 轮转）。
/// Core 的几何断言在 `WindowBackSelfCheck` 里——那是只依赖 WindowBackCore 的模块，够不到这里。
/// 全程不碰 AX / AppKit UI，不需要辅助功能授权。
enum SelfTest {
    private static var checks = 0
    private static var failures = 0

    /// 返回进程退出码：0 = 全部通过。
    static func run() -> Int32 {
        mergeMatchesAXAndCGIntoSingleAXEntry()
        mergeDropsPlaceholderOffscreenCG()
        mergeKeepsSamePidCoincidentWindows()
        mergeDeduplicatesAcrossPids()
        loggerRotatesAndKeepsWriting()
        print(failures == 0 ? "OK: \(checks) selftests passed" : "FAILED: \(failures)/\(checks) selftests")
        return failures == 0 ? 0 : 1
    }

    // MARK: - merge

    /// a) AX 有、CG 有、帧一致 → 只产出一条，且用 AX 那份（有标题/最小化状态）。
    private static func mergeMatchesAXAndCGIntoSingleAXEntry() {
        let frame = CGRect(x: 100, y: 100, width: 800, height: 600)
        let output = WindowSampler.merge(
            cg: [window(pid: 501, frame: frame, source: "cg")],
            ax: [window(pid: 501, frame: frame, source: "ax")]
        )
        expectEqual(output.windows.count, 1, "AX/CG 同帧只产出一条")
        expectEqual(output.windows.first?.source, "ax", "同帧时保留 AX 来源")
        expectEqual(output.droppedOffscreen.count, 0, "匹配上的 CG 条目不进 dropped")
    }

    /// b) 500×500 且非 onscreen 的 CG-only 条目：不进快照，单独计入 `placeholderCount`。
    private static func mergeDropsPlaceholderOffscreenCG() {
        let output = WindowSampler.merge(
            cg: [window(pid: 600, app: "Siri", frame: CGRect(x: 0, y: 0, width: 500, height: 500),
                       source: "cg", onscreen: false)],
            ax: []
        )
        expectEqual(output.windows.count, 0, "500×500 占位窗口不进快照")
        expectEqual(output.placeholderCount, 1, "占位窗口单独计数")
        expectEqual(output.droppedOffscreen.count, 0, "占位窗口不污染屏外漏报数")
    }

    /// c) L4 回归：同 pid、同帧的两条真窗口都保留（不能按 app+frame 合并）。
    private static func mergeKeepsSamePidCoincidentWindows() {
        let frame = CGRect(x: 40, y: 40, width: 800, height: 600)
        let output = WindowSampler.merge(
            cg: [window(pid: 501, frame: frame, source: "cg"),
                 window(pid: 501, frame: frame, source: "cg")],
            ax: [window(pid: 501, frame: frame, source: "ax")]
        )
        expectEqual(output.windows.count, 2, "同 pid 同帧的两条真窗口都保留")
        expectEqual(output.windows.filter { $0.source == "cg" }.count, 1, "两条里只有一条被 AX 匹配吃掉")
    }

    /// 去重本身仍要生效：AX/CG 报同一窗口但 pid 不同（App 多进程）时只留 AX 那条。
    private static func mergeDeduplicatesAcrossPids() {
        let frame = CGRect(x: 40, y: 40, width: 800, height: 600)
        let output = WindowSampler.merge(
            cg: [window(pid: 502, frame: frame, source: "cg")],
            ax: [window(pid: 501, frame: frame, source: "ax")]
        )
        expectEqual(output.windows.count, 1, "pid 不同的双报只留一条")
        expectEqual(output.windows.first?.source, "ax", "pid 不同时保留 AX 那条")
    }

    // MARK: - Logger

    /// d) 轮转：临时目录 + 小阈值，写过阈值后仍能继续写。
    private static func loggerRotatesAndKeepsWriting() {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory
            .appendingPathComponent("WindowBackSelfTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: directory) }

        let rotateAt: UInt64 = 512   // 留足余量：加一个日志字段也不会把断言挤红
        let logger = Logger(directory: directory, rotateAt: rotateAt)
        let payload = String(repeating: "x", count: 100)
        for index in 0..<40 {
            logger.note("fill \(index)", ["payload": payload])
        }
        logger.flush()

        let rotated = directory.appendingPathComponent("monitor.1.log")
        let current = directory.appendingPathComponent("monitor.log")
        expect(size(of: rotated) >= rotateAt, "超过阈值后轮转出 monitor.1.log", "size=\(size(of: rotated))")
        let sizeAfterRotation = size(of: current)
        expect(sizeAfterRotation > 0, "轮转后 monitor.log 重新有内容")

        logger.note("post-rotation marker", ["payload": payload])
        logger.flush()
        let text = (try? String(contentsOf: current, encoding: .utf8)) ?? ""
        expect(size(of: current) > sizeAfterRotation, "轮转后仍能继续写盘")
        expect(text.contains("post-rotation marker"), "轮转后的新行落在新的 monitor.log 里")
    }

    // MARK: - 断言辅助

    private static func expect(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        checks += 1
        guard !condition else { return }
        failures += 1
        let extra = detail()
        print("FAIL: \(name)\(extra.isEmpty ? "" : " — \(extra)")")
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ name: String) {
        expect(actual == expected, name, "got \(actual), want \(expected)")
    }

    private static func window(pid: Int32, app: String = "Notes", title: String = "note",
                               frame: CGRect, source: String, onscreen: Bool = true) -> WindowSample {
        WindowSample(pid: pid, app: app, title: title,
                     subrole: source == "ax" ? "AXStandardWindow" : "CGWindow",
                     frame: frame, minimized: false, fullscreen: false,
                     visibleRatio: 1, offscreen: false, source: source, onscreen: onscreen)
    }

    private static func size(of url: URL) -> UInt64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return 0 }
        return size.uint64Value
    }
}
