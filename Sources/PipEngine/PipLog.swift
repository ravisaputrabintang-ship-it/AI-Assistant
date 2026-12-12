import Foundation
import os
import PipCore

/// Pip's log: unified logging (subsystem local.pip.Pip) plus a plain file at
/// `~/Library/Logs/Pip/pip.log`. Transcripts and replies go only through
/// `debug`, which writes nothing unless debug mode is on.
public enum PipLog {
    public static var fileURL: URL = AppPaths.logsDir().appendingPathComponent("pip.log")
    /// Set by the app; returns whether debug mode is on.
    public static var debugEnabled: () -> Bool = { false }

    private static let logger = Logger(subsystem: "local.pip.Pip", category: "app")
    private static let queue = DispatchQueue(label: "local.pip.log")
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public static func info(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        append("INFO", message)
    }

    public static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        append("ERROR", message)
    }

    public static func debug(_ message: @autoclosure () -> String) {
        guard debugEnabled() else { return }
        let text = message()
        logger.debug("\(text, privacy: .private)")
        append("DEBUG", text)
    }

    /// Waits until every queued line is on disk.
    public static func flush() {
        queue.sync {}
    }

    private static func append(_ level: String, _ message: String) {
        let date = Date()
        queue.async {
            let line = "\(formatter.string(from: date)) \(level) \(message)\n"
            let url = fileURL
            let fm = FileManager.default
            if !fm.fileExists(atPath: url.path) {
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                fm.createFile(atPath: url.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        }
    }
}
