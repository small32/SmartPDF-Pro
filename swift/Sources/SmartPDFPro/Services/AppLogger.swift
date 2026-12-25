import Foundation

/// 追加写入文本日志。更新相关关键步骤写入 ~/Library/Logs/SmartPDF Pro/update.log，
/// 与 Rust 版路径和格式（epoch 秒 + 消息）保持一致。
enum AppLogger {
    static var logDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/SmartPDF Pro")
    static var updateLogFileName = "update.log"
    private static let writeLock = NSLock()

    static func record(_ message: String) {
        let safeMessage = message.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let line = "\(Int(Date().timeIntervalSince1970)) \(safeMessage)\n"
        guard let data = line.data(using: .utf8) else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        let directory = logDirectory
        let file = directory.appendingPathComponent(updateLogFileName)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: file.path) {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: file)
            }
        } catch {
            // 日志写入失败不能影响主流程。
        }
    }
}