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

    /// True when asking Gemini again a moment later may work: a timeout, an empty answer, or a network or
    /// server error. False for quota and a rejected key, which retrying cannot fix, and for "blocked" and
    /// "no-key", which mean the Allow Internet switch or the key changed during the request.
    public var isTransient: Bool {
        switch self {
        case .timeout, .noText: true
        case .quota, .keyRejected: false
        case .other(let detail): detail != "blocked" && detail != "no-key"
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

/// Errors thrown by the Gemini client. `blocked`: the request was refused before sending (Allow Internet is off,
/// or the URL is not allowed). `noKey`: no key is saved. An answer with no text is `failure(.noText)`.
public enum GeminiError: Error, Equatable, Sendable {
    case blocked
    case noKey
    case failure(GeminiFailure)
}

/// What to do after a Gemini attempt failed before any text arrived.
public enum OnlineFailureAction: Equatable, Sendable {
    /// Ask Gemini once more.
    case retry
    /// Stop. Tell the user to try again. The local model is not loaded and no back-off starts.
    case giveUp
    /// Answer this question with the local model. `backoff`: also stop using Gemini for a while.
    case local(backoff: Bool)
}

/// What to do after a Gemini attempt: answer this question locally, or keep what Gemini gave.
public enum FallbackRule {
    /// How many times Pip asks Gemini for one question.
    public static let maxOnlineAttempts = 2

    /// What to do after a Gemini attempt failed with no text. A failure that retrying cannot fix goes local
    /// with a back-off. If the network dropped or the Allow Internet switch went off (`stillOnline` false),
    /// this question goes local without a back-off. Otherwise a hiccup gets one more try, and then Pip
    /// gives up: loading the 2.7 GB local model for a hiccup freezes a small Mac.
    public static func afterFailure(_ failure: GeminiFailure, attempt: Int, stillOnline: Bool) -> OnlineFailureAction {
        guard failure.isTransient else { return .local(backoff: true) }
        guard stillOnline else { return .local(backoff: false) }
        return attempt < maxOnlineAttempts ? .retry : .giveUp
    }

    /// The failure an error from a Gemini attempt stands for; nil for a cancellation (the user stopped it).
    /// `blocked` and `noKey` only happen in a race after `BrainChooser.choose` said online.
    public static func failure(for error: Error) -> GeminiFailure? {
        if error is CancellationError { return nil }
        switch error as? GeminiError {
        case .failure(let failure): return failure
        case .blocked: return .other("blocked")
        case .noKey: return .other("no-key")
        case nil: return .other("unknown")
        }
    }

    /// The failure to fall back for, or nil to keep Gemini's answer: it succeeded, or some text was already
    /// shown and spoken (never said twice), or the user stopped it. A stream that ends with neither text nor
    /// an error gave no answer: `.noText`.
    public static func shouldFallBack(error: Error?, gotText: Bool) -> GeminiFailure? {
        if gotText { return nil }
        guard let error else { return .noText }
        return failure(for: error)
    }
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

    /// Starts a back-off. One already running is never shortened (a timeout just after a quota error
    /// keeps the 900 s), only lengthened.
    public mutating func recordFailure(_ failure: GeminiFailure, at date: Date) {
        lastFailure = failure
        let backoff = failure == .quota ? Self.quotaBackoff : Self.otherBackoff
        let end = date.addingTimeInterval(backoff)
        backoffUntil = max(backoffUntil ?? end, end)
    }

    /// Clears the last failure. An active back-off is left alone, so a success can't shorten it.
    public mutating func recordSuccess() {
        lastFailure = nil
    }
}
