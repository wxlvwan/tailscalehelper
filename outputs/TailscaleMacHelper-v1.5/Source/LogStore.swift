import Foundation

final class LogStore {
    static let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/TailscaleDirectHelper")
    let directory: URL
    let fileLimit: Int
    private let rawLimit: Int
    private let summaryLimit: Int
    private let now: () -> Date
    private let queue = DispatchQueue(label: "local.jonebin.directhelper.logs")
    private var handle: FileHandle?
    private(set) var active: URL?
    private var activeDay = ""
    private var size = 0
    private var lastCleanup: Date?
    private var previousMessage: String?
    private var repeated = 0
    var onError: ((String) -> Void)?
    init(directory: URL = LogStore.directory, fileLimit: Int = 1_048_576,
         rawLimit: Int = 20 * 1_048_576, summaryLimit: Int = 2 * 1_048_576,
         now: @escaping () -> Date = { Date() }) {
        self.directory = directory; self.fileLimit = fileLimit; self.rawLimit = rawLimit
        self.summaryLimit = summaryLimit; self.now = now
    }
    private func ensureDirectory() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.path) {
            let v = try directory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard v.isSymbolicLink != true, v.isDirectory == true else { throw CocoaError(.fileWriteInvalidFileName) }
        } else {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
    func append(_ message: String) {
        queue.sync {
            do {
                if message == previousMessage { repeated += 1; return }
                if repeated > 0 { try write("相同状态重复 \(repeated) 次。", at: now()); repeated = 0 }
                previousMessage = message
                try write(message, at: now())
            } catch { onError?("日志写入失败：" + error.localizedDescription) }
        }
    }
    private func write(_ message: String, at date: Date) throws {
        try ensureDirectory()
        let format = ISO8601DateFormatter()
        let data = Data("[\(format.string(from: date))] \(String(message.prefix(32000)))\n".utf8)
        let day = String(format.string(from: date).prefix(10))
        if handle == nil || activeDay != day || size + data.count > fileLimit {
            try? handle?.close(); handle = nil; active = nil
            let url = directory.appendingPathComponent("daily_\(day)_\(UUID().uuidString).log")
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
            handle = try FileHandle(forWritingTo: url); active = url; activeDay = day; size = 0
            try writeHeader(date: date)
            try cleanupLocked(at: date)
        }
        try handle?.write(contentsOf: data); size += data.count
        if lastCleanup.map({ date.timeIntervalSince($0) >= 86400 }) ?? true { try cleanupLocked(at: date) }
    }
    private func writeHeader(date: Date) throws {
        let data = Data("# Tailscale 直连助手 v1.4；原始日志保留7天/20MB，摘要30天/2MB；仅清理助手日志。\n".utf8)
        try handle?.write(contentsOf: data); size += data.count
    }
    func saveEpisode(_ episode: Episode) {
        queue.sync {
            do {
                try ensureDirectory()
                let url = directory.appendingPathComponent("episode_\(episode.id).json")
                // Never overwrite through a symlink or an unexpected file.
                if FileManager.default.fileExists(atPath: url.path) {
                    let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                    guard values.isSymbolicLink != true, values.isRegularFile == true else { throw CocoaError(.fileWriteInvalidFileName) }
                }
                let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
                try encoder.encode(episode).write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                try cleanupLocked(at: now())
            } catch { onError?("统计保存失败：" + error.localizedDescription) }
        }
    }
    func cleanup() { queue.sync { do { try ensureDirectory(); try cleanupLocked(at: now()) } catch { onError?("日志整理失败：" + error.localizedDescription) } } }
    private func files() throws -> [(URL, Date, Int, Bool)] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]).compactMap { url in
            let name = url.lastPathComponent
            let raw = name.range(of: #"^(?:run_[0-9]{8}_[0-9]{6}_[0-9A-Fa-f]{6}|daily_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9A-Fa-f-]{36})\.log$"#, options: .regularExpression) != nil
            let summary = name.range(of: #"^episode_[0-9A-Fa-f-]{36}\.json$"#, options: .regularExpression) != nil
            guard raw || summary else { return nil }
            let v = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey])
            guard v.isRegularFile == true, v.isSymbolicLink != true else { return nil }
            return (url, v.contentModificationDate ?? .distantPast, v.fileSize ?? 0, summary)
        }
    }
    private func cleanupLocked(at date: Date) throws {
        let fm = FileManager.default
        let entries = try files()
        for summary in [false, true] {
            let selected = entries.filter { $0.3 == summary }.sorted { $0.1 < $1.1 }
            let maxAge: TimeInterval = summary ? 30 * 86400 : 7 * 86400
            // Active file is bounded separately and cannot be unlinked during a write.
            var closedSize = selected.filter { $0.0 != active }.reduce(0) { $0 + $1.2 }
            let limit = summary ? summaryLimit : rawLimit
            for (url, modified, bytes, _) in selected where url != active {
                if date.timeIntervalSince(modified) > maxAge || closedSize > limit {
                    try fm.removeItem(at: url); closedSize -= bytes
                }
            }
        }
        lastCleanup = date
    }
    func export(to destination: URL, since: Date, episode: Episode?) throws {
        try queue.sync {
            try ensureDirectory()
            let fm = FileManager.default
            try fm.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for (url, modified, _, summary) in try files() where modified >= since || (summary && url.lastPathComponent == "episode_\(episode?.id ?? "").json") {
                try fm.copyItem(at: url, to: destination.appendingPathComponent(url.lastPathComponent))
            }
            try "包含按修改时间选择的诊断文件（每日文件可能含更早记录）；本地端点可能出现在原始日志中。\n".write(to: destination.appendingPathComponent("说明.txt"), atomically: true, encoding: .utf8)
        }
    }
    func flush() { queue.sync { try? handle?.synchronize() } }
    deinit { try? handle?.close() }
}
