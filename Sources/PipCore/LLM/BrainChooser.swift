import Foundation

/// Whether Gemini can answer a question now. `unavailable` carries the reason, which goes to the log and
/// picks the short message the user sees (`OfflineNotice`). Pip has no offline model.
public enum Brain: Equatable, Sendable {
    case online
    case unavailable(reason: String)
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
    /// Stop. Tell the user to try again. No back-off starts.
    case giveUp
    /// Gemini can't answer this question. Tell the user why. `backoff`: also stop asking Gemini for a while.
    case unavailable(backoff: Bool)
}

/// What to do after a Gemini attempt fails: ask again, give up, or report that Gemini is unavailable.
public enum FallbackRule {
    /// How many times Pip asks Gemini for one question.
    public static let maxOnlineAttempts = 2

    /// What to do after a Gemini attempt failed with no text. A failure that retrying cannot fix is
    /// unavailable with a back-off. If the network dropped or the Allow Internet switch went off
    /// (`stillOnline` false), it is unavailable without a back-off. Otherwise a hiccup gets one more try,
    /// and then Pip gives up.
    public static func afterFailure(_ failure: GeminiFailure, attempt: Int, stillOnline: Bool) -> OnlineFailureAction {
        guard failure.isTransient else { return .unavailable(backoff: true) }
        guard stillOnline else { return .unavailable(backoff: false) }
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

/// Decides whether Gemini can answer, and remembers recent Gemini failures for back-off.
public struct BrainChooser: Sendable {
    public static let firstTextTimeout: TimeInterval = 8
    public static let quotaBackoff: TimeInterval = 900
    public static let otherBackoff: TimeInterval = 60

    /// Set by `recordFailure`, cleared by `recordSuccess`.
    public private(set) var lastFailure: GeminiFailure?
    private var backoffUntil: Date?
    private var modelQuotaUntil: [String: Date] = [:]

    public init() {}

    /// Checks in order: internet off, no key, network down, then back-off. The first that applies wins.
    public func choose(internetAllowed: Bool, hasKey: Bool, networkUp: Bool, now: Date) -> Brain {
        guard internetAllowed else { return .unavailable(reason: "internet-off") }
        guard hasKey else { return .unavailable(reason: "no-key") }
        guard networkUp else { return .unavailable(reason: "offline") }
        if let backoffUntil, now < backoffUntil {
            // Say what went wrong while the pause lasts, not just that Gemini is busy.
            switch lastFailure {
            case .quota: return .unavailable(reason: "quota")
            case .keyRejected: return .unavailable(reason: "key-rejected")
            default: return .unavailable(reason: "backoff")
            }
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

    /// This model's free quota is used up: skip it for the next 15 minutes instead of asking it first and
    /// waiting for the error on every question.
    public mutating func recordModelQuota(_ model: String, at date: Date) {
        modelQuotaUntil[model] = date.addingTimeInterval(Self.quotaBackoff)
    }

    public func modelQuotaActive(_ model: String, now: Date) -> Bool {
        if let until = modelQuotaUntil[model] { return now < until }
        return false
    }

    /// The first model in `ModelChain.order` whose quota isn't known to be used up, or nil if all are.
    public func availableModel(selected: String, fallbacks: [String], now: Date) -> String? {
        ModelChain.order(selected: selected, fallbacks: fallbacks)
            .first { !modelQuotaActive($0, now: now) }
    }

    /// Clears the last failure. An active back-off is left alone, so a success can't shorten it.
    public mutating func recordSuccess() {
        lastFailure = nil
    }
}

/// The short message shown (and spoken) when Gemini can't answer. Says what happened and what to do.
public enum OfflineNotice {
    /// For a `Brain.unavailable` reason: "internet-off", "no-key", "offline" or "backoff".
    public static func message(reason: String) -> String {
        switch reason {
        case "internet-off": "I need the internet to answer that. Turn on Allow Internet in Control Center."
        case "no-key": "I need a Gemini API key to answer. Add one in Control Center, AI."
        case "quota": message(for: .quota)
        case "key-rejected": message(for: .keyRejected)
        case "offline": "I'm offline right now. I can open apps and change settings, but I can't answer questions."
        default: "Gemini isn't answering right now. Try again in a moment."
        }
    }

    /// For a Gemini attempt that failed.
    public static func message(for failure: GeminiFailure) -> String {
        switch failure {
        case .quota: "Gemini's free limit is used up for now. Try again in a few minutes."
        case .keyRejected: "Gemini didn't accept the API key. Check it in Control Center, AI."
        case .timeout, .noText, .other: "Gemini isn't answering right now. Try again in a moment."
        }
    }
}

/// How long Pip skips Gemini's neural voice after it failed, so each sentence doesn't wait for a failing
/// request before the system voice starts.
public enum NeuralTTSPause {
    public static let quota: TimeInterval = 600
    public static let other: TimeInterval = 60

    public static func seconds(for error: Error) -> TimeInterval {
        FallbackRule.failure(for: error) == .quota ? quota : other
    }
}

/// The order Pip tries Gemini models in: the one chosen in settings first, then the fallbacks.
public enum ModelChain {
    public static func order(selected: String, fallbacks: [String]) -> [String] {
        var seen = Set<String>()
        return ([selected] + fallbacks)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
