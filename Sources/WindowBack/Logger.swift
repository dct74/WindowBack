import CoreGraphics
import Foundation
import WindowBackCore

/// JSONL 日志：一行一个事件，方便事后用 jq/脚本分析。
final class Logger {
    static let shared = Logger()

    /// 默认日志目录；`--selftest` 用临时目录 + 小阈值跑轮转，不碰真实日志。
    static let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/WindowBack", isDirectory: true)

    private let directory: URL
    private let fileURL: URL
    private let queue = DispatchQueue(label: "dev.dct74.windowback.log")
    private var handle: FileHandle?
    private let rotateAt: UInt64

    private convenience init() {
        self.init(directory: Logger.defaultDirectory)
    }

    init(directory logs: URL, rotateAt: UInt64 = 8 * 1024 * 1024) {
        directory = logs
        fileURL = logs.appendingPathComponent("monitor.log")
        self.rotateAt = rotateAt
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        rotateIfNeeded()
        handle = openHandle()
    }

    var path: String { fileURL.path }

    /// 等队列里已排的写盘落地（自检用：写完要读文件才能断言轮转）。
    func flush() { queue.sync {} }

    func displayEvent(_ event: DisplayEvent, extra: [String: Any] = [:]) {
        var payload: [String: Any] = [
            "kind": "display",
            "source": event.source,
            "flags": event.flags,
            "topologyChanged": event.topologyChanged,
            "nowBuiltinOnly": event.nowBuiltinOnly,
            "previous": encode(screens: event.previous),
            "current": encode(screens: event.current)
        ]
        for (k, v) in extra { payload[k] = v }
        write(payload)
    }

    func snapshot(_ windows: [WindowSample], trigger: String, seq: Int, note: String = "",
                  droppedOffscreen: [String] = [], placeholderCount: Int = 0) {
        let entries: [[String: Any]] = windows.map { w in
            [
                "pid": Int(w.pid), "app": w.app, "title": w.title, "subrole": w.subrole,
                "x": w.frame.origin.x, "y": w.frame.origin.y,
                "w": w.frame.width, "h": w.frame.height,
                "minimized": w.minimized, "fullscreen": w.fullscreen, "source": w.source, "onscreen": w.onscreen,
                "visibleRatio": (w.visibleRatio * 1000).rounded() / 1000,
                "offscreen": w.offscreen
            ]
        }
        var payload: [String: Any] = [
            "kind": "snapshot", "trigger": trigger, "seq": seq,
            "axTrusted": WindowSampler.axTrusted,
            "screens": encode(screens: DisplayQuery.screens()),
            "windows": entries
        ]
        if !note.isEmpty { payload["note"] = note }
        // 完全屏外、App 又没有 AX 元素的窗口不会进 windows，至少把数量与摘要留下。
        if placeholderCount > 0 { payload["placeholderDropped"] = placeholderCount }
        if !droppedOffscreen.isEmpty {
            payload["cgOnlyOffscreenDropped"] = droppedOffscreen.count
            payload["cgOnlyOffscreen"] = Array(droppedOffscreen.prefix(10))
        }
        write(payload)
    }

    func note(_ message: String, _ extra: [String: Any] = [:]) {
        var payload: [String: Any] = ["kind": "note", "message": message]
        for (k, v) in extra { payload[k] = v }
        write(payload)
    }

    private func encode(screens: [ScreenArea]) -> [[String: Any]] {
        screens.map { s in
            [
                "id": Int(s.displayID), "builtin": s.isBuiltin, "asleep": s.isAsleep,
                "x": s.frame.origin.x, "y": s.frame.origin.y,
                "w": s.frame.width, "h": s.frame.height,
                "vx": s.visibleFrame.origin.x, "vy": s.visibleFrame.origin.y,
                "vw": s.visibleFrame.width, "vh": s.visibleFrame.height
            ]
        }
    }

    private func write(_ payload: [String: Any]) {
        var dict = payload
        dict["t"] = ISO8601DateFormatter.threadSafe.string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"
        queue.async { [weak self] in
            guard let self, let data = line.data(using: .utf8) else { return }
            // 上一次打开失败过就在下一行补开，不然 handle 一直是 nil，日志永久静默。
            if self.handle == nil { self.handle = self.openHandle() }
            guard let handle = self.handle else { return }
            handle.write(data)
            if handle.offsetInFile > self.rotateAt {
                handle.closeFile()
                self.handle = nil
                self.rotateIfNeeded()
                self.handle = self.openHandle()
            }
        }
    }

    /// 轮转会把 monitor.log 移成 monitor.1.log，紧接着 `FileHandle(forWritingTo:)`
    /// 会因文件不存在返回 nil（以前被 `try?` 吞掉，handle 就此永久为 nil）。
    /// 所以先确保文件存在再打开；失败重试一次，仍失败写 stderr 留痕。
    private func openHandle() -> FileHandle? {
        for _ in 0..<2 {
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            }
            if let opened = try? FileHandle(forWritingTo: fileURL) {
                opened.seekToEndOfFile()
                return opened
            }
        }
        FileHandle.standardError.write(Data("WindowBack: cannot open log \(fileURL.path)\n".utf8))
        return nil
    }

    private func rotateIfNeeded() {
        let fm = FileManager.default
        guard let size = try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? UInt64, size > rotateAt else { return }
        let old = directory.appendingPathComponent("monitor.1.log")
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: fileURL, to: old)
    }
}

extension ISO8601DateFormatter {
    static let threadSafe: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
