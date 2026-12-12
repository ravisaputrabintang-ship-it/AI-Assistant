/// Second opinions on whisper's language guess, which judges by the sound of the voice.
/// Found on the user's own clips (2026-12-12): their English was judged Indonesian (96%) while the
/// text came out in English; their Indonesian was judged English at only 33% and misheard.
public enum LanguageCheck {
    /// Below this, whisper's top guess is a coin toss.
    public static let unsureBelow: Float = 0.4
    /// How sure the text detector must be to overrule whisper.
    public static let textConfidence: Double = 0.9
    /// Fewer letters than this is too little text to judge.
    public static let minLetters = 8

    /// The language the written text is actually in, when that is confidently one of the user's
    /// languages and not `current`. nil = keep `current`.
    public static func textLanguage(current: String, text: String, hypotheses: [String: Double],
                                    preferred: [String]) -> String? {
        guard letters(in: text) >= minLetters,
              let best = hypotheses.max(by: { $0.value < $1.value }),
              best.value >= textConfidence, best.key != current, preferred.contains(best.key)
        else { return nil }
        return best.key
    }

    /// When whisper is unsure, the user's home language is worth a second transcription.
    public static func homeLanguageToTry(probabilities: [String: Float], chosen: String, home: String?) -> String? {
        guard let home, home != chosen,
              let top = probabilities.values.max(), top < unsureBelow else { return nil }
        return home
    }

    /// A transcription forced into `home` counts only if the text really is in `home`
    /// (forced onto English speech, whisper usually just writes English).
    public static func acceptsHomeTranscript(home: String, text: String, hypotheses: [String: Double]) -> Bool {
        letters(in: text) >= minLetters && (hypotheses[home] ?? 0) >= textConfidence
    }

    /// The first system language (e.g. "id-ID") that the user also speaks to Pip.
    public static func homeLanguage(systemLanguages: [String], preferred: [String]) -> String? {
        systemLanguages
            .map { String($0.split(separator: "-").first ?? "") }
            .first { preferred.contains($0) }
    }

    static func letters(in text: String) -> Int {
        text.unicodeScalars.filter { $0.properties.isAlphabetic }.count
    }
}
