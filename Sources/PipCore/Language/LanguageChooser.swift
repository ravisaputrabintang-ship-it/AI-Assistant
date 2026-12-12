/// Whisper often confuses closely related languages (e.g. Indonesian ↔ Malay).
/// Pairs here are settled in favour of whichever side the user actually speaks.
private let confusablePairs: [String: String] = ["ms": "id", "id": "ms"]

public struct LanguageDecision: Equatable, Sendable {
    public let code: String
    public let overridden: Bool
    public init(code: String, overridden: Bool) {
        self.code = code
        self.overridden = overridden
    }
}

public enum LanguageChooser {
    /// Picks the language Pip should use for this clip.
    ///
    /// Order: the top guess wins unless it isn't one the user speaks, in which
    /// case a preferred language is substituted — either the top guess's known
    /// confusable partner, or (if the top guess is only narrowly ahead of a
    /// preferred language) that preferred language.
    public static func decide(probabilities: [String: Float], preferred: [String],
                               closeGap: Float = 0.2) -> LanguageDecision {
        guard let top = probabilities.max(by: { $0.value < $1.value }) else {
            return LanguageDecision(code: preferred.first ?? "en", overridden: true)
        }
        if preferred.contains(top.key) {
            return LanguageDecision(code: top.key, overridden: false)
        }
        if let partner = confusablePairs[top.key], preferred.contains(partner) {
            return LanguageDecision(code: partner, overridden: true)
        }
        let bestPreferred = preferred
            .compactMap { code in probabilities[code].map { (code, $0) } }
            .max(by: { $0.1 < $1.1 })
        if let bestPreferred, top.value - bestPreferred.1 <= closeGap {
            return LanguageDecision(code: bestPreferred.0, overridden: true)
        }
        return LanguageDecision(code: top.key, overridden: false)
    }
}
