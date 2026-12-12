import Foundation

/// Which model answers a question. `local` carries the reason, which goes to the log.
public enum Brain: Equatable, Sendable {
    case online
    case local(reason: String)
}

/// Why a Gemini attempt failed. Decides how long Pip waits before trying Gemini again.
public enum GeminiFailure: Equatable, Sendable {
    case quota
    case keyRejected
    case timeout
    case noText
    case other(String)

    public var logReason: String {
        switch self {
        case .quota: "http-429"
        case .keyRejected: "key-rejected"
        case .timeout: "timeout"
        case .noText: "no-text"
        case .other(let detail): "error:\(detail)"
        }
    }

    /// Maps an HTTP status and Google's error status string to a failure. Quota is checked first.
    public static func from(httpStatus: Int, errorStatus: String?) -> GeminiFailure {
        if httpStatus == 429 || errorStatus == "RESOURCE_EXHAUSTED" {
            return .quota
        }
        if httpStatus == 401 || httpStatus == 403 || (httpStatus == 400 && errorStatus == "API_KEY_INVALID") {
            return .keyRejected
        }
        return .other("http-\(httpStatus)")
    }
}

/// Errors thrown by the Gemini client. `blocked` means Gemini answered with no text (for example a safety block).
public enum GeminiError: Error, Equatable, Sendable {
    case blocked
    case noKey
    case failure(GeminiFailure)
}

/// Decides between Gemini and the local model, and remembers recent Gemini failures for back-off.
public struct BrainChooser: Sendable {
    public static let firstTextTimeout: TimeInterval = 8
    public static let quotaBackoff: TimeInterval = 900
    public static let otherBackoff: TimeInterval = 60

    /// Set by `recordFailure`, cleared by `recordSuccess`.
    public private(set) var lastFailure: GeminiFailure?
    private var backoffUntil: Date?

    public init() {}

    /// Checks in order: internet off, no key, network down, then back-off. The first that applies wins.
    public func choose(internetAllowed: Bool, hasKey: Bool, networkUp: Bool, now: Date) -> Brain {
        guard internetAllowed else { return .local(reason: "internet-off") }
        guard hasKey else { return .local(reason: "no-key") }
        guard networkUp else { return .local(reason: "offline") }
        if let backoffUntil, now < backoffUntil {
            return .local(reason: "backoff")
        }
        return .online
    }

    public mutating func recordFailure(_ failure: GeminiFailure, at date: Date) {
        lastFailure = failure
        let backoff = failure == .quota ? Self.quotaBackoff : Self.otherBackoff
        backoffUntil = date.addingTimeInterval(backoff)
    }

    /// Clears the last failure. An active back-off is left alone, so a success can't shorten it.
    public mutating func recordSuccess() {
        lastFailure = nil
    }
}
