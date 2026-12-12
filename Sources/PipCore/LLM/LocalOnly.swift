import Foundation

/// Which hosts Pip may talk to. Every HTTP request is checked here before it's sent.
/// Localhost is always allowed. The Gemini host is allowed only when the user has turned on Allow Internet.
public enum NetworkPolicy {
    public static let geminiHost = "generativelanguage.googleapis.com"

    public static func isAllowed(_ url: URL, internetAllowed: Bool) -> Bool {
        guard let host = url.host(percentEncoded: false) else { return false }
        if url.scheme == "http", ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) {
            return true
        }
        return internetAllowed && url.scheme == "https" && host == geminiHost
    }
}

/// Pip talks to nothing but this Mac unless Allow Internet is on. Kept for the existing local-only callers.
public enum LocalOnly {
    public static func isAllowed(_ url: URL) -> Bool {
        NetworkPolicy.isAllowed(url, internetAllowed: false)
    }
}
