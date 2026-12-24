import Foundation
import UIKit

/// 会落盘的日志。
///
/// 两个用途：
/// - 界面里看最近若干行（内存里留 `capacity` 行）；
/// - 同时追加写 `Documents/LunaMotion/luna-log.txt`，App 里直接点「导出日志」就能发出去，
///   不需要连电脑、也不需要 Xcode 控制台。出问题只要一份 txt 就够定位。
///
/// 媒体码流另存一份 `media-sample.bin`（只存开头 1 MB）：图传开不出画面时，
/// 有这个文件就能在电脑上看清相机到底推的是什么封装、什么编码。
final class LunaLog: ObservableObject, @unchecked Sendable {
    static let shared = LunaLog()

    static let directoryName = "LunaMotion"
    static let logFileName = "luna-log.txt"
    static let captureFileName = "media-sample.bin"

    @Published private(set) var lines: [String] = []

    let directory: URL
    let logURL: URL
    let captureURL: URL

    private let capacity = 3000
    private let fileQueue = DispatchQueue(label: "luna.log.file", qos: .utility)
    private let formatter: DateFormatter
    private var wroteHeader = false
    private var captureBytes = 0
    private let captureLimit = 1 << 20

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = docs.appendingPathComponent(Self.directoryName, isDirectory: true)
        self.directory = directory
        logURL = directory.appendingPathComponent(Self.logFileName)
        captureURL = directory.appendingPathComponent(Self.captureFileName)

        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        self.formatter = formatter

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // 每次启动开新的一份：上一次的留成 .prev.txt，方便对比"这版和上版哪里不一样"
        if FileManager.default.fileExists(atPath: logURL.path) {
            let previous = directory.appendingPathComponent("luna-log.prev.txt")
            try? FileManager.default.removeItem(at: previous)
            try? FileManager.default.moveItem(at: logURL, to: previous)
        }
        try? FileManager.default.removeItem(at: captureURL)
        writeHeader()
    }

    // MARK: - 写

    /// 记一行。可以在任何线程调用。
    func log(_ message: String, tag: String = "app") {
        let line = "\(formatter.string(from: Date())) [\(tag)] \(message)"
        DispatchQueue.main.async {
            self.lines.append(line)
            if self.lines.count > self.capacity {
                self.lines.removeFirst(self.lines.count - self.capacity)
            }
        }
        fileQueue.async { self.append(line) }
    }

    /// 把媒体码流开头的一段存下来（只会写一次，超过上限就停）。
    func capture(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        fileQueue.async {
            guard self.captureBytes < self.captureLimit else { return }
            let room = self.captureLimit - self.captureBytes
            let slice = Array(bytes.prefix(room))
            self.captureBytes += slice.count
            if !FileManager.default.fileExists(atPath: self.captureURL.path) {
                FileManager.default.createFile(atPath: self.captureURL.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: self.captureURL) else { return }
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(slice))
        }
    }

    func clear() {
        lines.removeAll()
        fileQueue.async {
            try? FileManager.default.removeItem(at: self.logURL)
            try? FileManager.default.removeItem(at: self.captureURL)
            self.captureBytes = 0
            self.wroteHeader = false
            self.writeHeader()
        }
    }

    var captureSizeText: String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: captureURL.path),
              let size = attributes[.size] as? Int, size > 0 else { return "无" }
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    // MARK: - 文件

    private func makeHeader() -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let device = UIDevice.current
        return [
            "==== Luna 体感 日志 ====",
            "时间：\(Date())",
            "App：\(version) (\(build))",
            "系统：\(device.systemName) \(device.systemVersion)",
            "机型：\(device.model) / \(device.name)",
            "",
        ].joined(separator: "\n")
    }

    private func writeHeader() {
        append(makeHeader())
        wroteHeader = true
    }

    private func append(_ text: String) {
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: logURL) else { return }
        defer { try? handle.close() }
        try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((text + "\n").utf8))
        _ = wroteHeader
    }
}
