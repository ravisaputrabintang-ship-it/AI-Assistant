import Foundation

/// Pip talks to nothing but this Mac. Every HTTP request is checked here before it's sent.
public enum LocalOnly {
    public static func isAllowed(_ url: URL) -> Bool {
        guard url.scheme == "http", let host = url.host(percentEncoded: false) else { return false }
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
    }
}
