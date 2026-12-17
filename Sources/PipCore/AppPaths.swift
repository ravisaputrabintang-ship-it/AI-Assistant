import Foundation

/// Where Pip keeps its files. Everything lives under the user's home folder.
public enum AppPaths {
    /// `~/Library/Logs/Pip`: pip.log and latency.jsonl.
    public static func logsDir(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Logs/Pip", isDirectory: true)
    }

    /// `~/Library/Application Support/Pip/models`: whisper model files.
    public static func modelsDir(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/Pip/models", isDirectory: true)
    }

    /// `~/Library/Application Support/Pip/debug`: clips and screenshots, only in debug mode.
    public static func debugDir(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/Pip/debug", isDirectory: true)
    }
}
