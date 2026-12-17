import Foundation
import os
import PipCore

/// Structured latency telemetry event appended as NDJSON to `~/Library/Logs/Pip/latency.jsonl`.
public struct LatencyRecord: Codable, Sendable {
    public var timestamp: String
    public var turnID: UInt64
    public var brain: String
    public var language: String
    public var sttMs: Int?
    public var routeMs: Int?
    public var firstTokenMs: Int?
    public var firstAudioMs: Int?
    public var totalMs: Int?
    public var usedScreen: Bool
    public var toolCount: Int

    public init(timestamp: String, turnID: UInt64, brain: String, language: String,
                sttMs: Int? = nil, routeMs: Int? = nil, firstTokenMs: Int? = nil,
                firstAudioMs: Int? = nil, totalMs: Int? = nil,
                usedScreen: Bool = false, toolCount: Int = 0) {
        self.timestamp = timestamp
        self.turnID = turnID
        self.brain = brain
        self.language = language
        self.sttMs = sttMs
        self.routeMs = routeMs
        self.firstTokenMs = firstTokenMs
        self.firstAudioMs = firstAudioMs
        self.totalMs = totalMs
        self.usedScreen = usedScreen
        self.toolCount = toolCount
    }
}

/// Pip's thread-safe rotating log (5 MB max per file, 3 backups) + `latency.jsonl` writer.
/// Transcripts and replies go only through `debug`, which writes nothing unless debug mode is on.
public enum PipLog {
    private struct Config: Sendable {
        var fileURL: URL = AppPaths.logsDir().appendingPathComponent("pip.log")
        var latencyURL: URL = AppPaths.logsDir().appendingPathComponent("latency.jsonl")
        var debugEnabled: @Sendable () -> Bool = { false }
        var recentLines: [String] = []
    }

    private static let maxFileBytes: UInt64 = 5 * 1024 * 1024
    private static let maxBackups = 3
    private static let maxRecentLines = 200
    private static let config = OSAllocatedUnfairLock(initialState: Config())
    private static let logger = Logger(subsystem: "local.pip.Pip", category: "app")
    private static let queue = DispatchQueue(label: "local.pip.log", qos: .utility)

    public static var fileURL: URL {
        get { config.withLock { $0.fileURL } }
        set { config.withLock { $0.fileURL = newValue } }
    }

    public static var latencyURL: URL {
        get { config.withLock { $0.latencyURL } }
        set { config.withLock { $0.latencyURL = newValue } }
    }

    /// Set by the app; returns whether debug mode is on.
    public static var debugEnabled: @Sendable () -> Bool {
        get { config.withLock { $0.debugEnabled } }
        set { config.withLock { $0.debugEnabled = newValue } }
    }

    /// Snapshot of the last ~200 log lines for the Control Center Diagnostics view.
    public static func recentLines() -> [String] {
        config.withLock { $0.recentLines }
    }

    public static func info(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        append("INFO", message)
    }

    public static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        append("ERROR", message)
    }

    public static func debug(_ message: @autoclosure () -> String) {
        let enabled = config.withLock { $0.debugEnabled() }
        guard enabled else { return }
        let text = message()
        logger.debug("\(text, privacy: .private)")
        append("DEBUG", text)
    }

    /// Appends one structured JSON line to `latency.jsonl`.
    public static func recordLatency(_ record: LatencyRecord) {
        let url = config.withLock { $0.latencyURL }
        queue.async {
            guard let data = try? JSONEncoder().encode(record) else { return }
            var line = data
            line.append(0x0A)
            writeBytes(line, to: url, rotate: true)
        }
    }

    /// Waits until every queued line is flushed to disk.
    public static func flush() {
        queue.sync {}
    }

    private static func append(_ level: String, _ message: String) {
        let date = Date()
        let url = config.withLock { $0.fileURL }
        let stamp = formatISO(date)
        let line = "\(stamp) \(level) \(message)"
        config.withLock { state in
            state.recentLines.append(line)
            if state.recentLines.count > maxRecentLines {
                state.recentLines.removeFirst(state.recentLines.count - maxRecentLines)
            }
        }
        queue.async {
            writeBytes(Data((line + "\n").utf8), to: url, rotate: true)
        }
    }

    private static func formatISO(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    private static func writeBytes(_ data: Data, to url: URL, rotate: Bool) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: nil)
        } else if rotate,
                  let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? UInt64,
                  size >= maxFileBytes {
            rotateFile(at: url, fm: fm)
            fm.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

    private static func rotateFile(at url: URL, fm: FileManager) {
        for idx in stride(from: maxBackups, through: 1, by: -1) {
            let dst = URL(fileURLWithPath: "\(url.path).\(idx)")
            let src = idx == 1 ? url : URL(fileURLWithPath: "\(url.path).\(idx - 1)")
            try? fm.removeItem(at: dst)
            if fm.fileExists(atPath: src.path) {
                try? fm.moveItem(at: src, to: dst)
            }
        }
    }
}
