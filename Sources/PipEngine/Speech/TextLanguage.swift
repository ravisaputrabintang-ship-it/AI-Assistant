import NaturalLanguage

/// Which of the user's languages a piece of text is written in (Apple's on-device detector).
public enum TextLanguage {
    /// Probabilities keyed by primary language code ("en", "id", "zh"…), limited to `preferred`.
    public static func hypotheses(_ text: String, preferred: [String]) -> [String: Double] {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = preferred.flatMap { code -> [NLLanguage] in
            code == "zh" ? [.simplifiedChinese, .traditionalChinese] : [NLLanguage(rawValue: code)]
        }
        recognizer.processString(text)
        var result: [String: Double] = [:]
        for (language, p) in recognizer.languageHypotheses(withMaximum: max(preferred.count, 2)) {
            let code = String(language.rawValue.split(separator: "-").first ?? "")
            result[code, default: 0] += p
        }
        return result
    }
}
