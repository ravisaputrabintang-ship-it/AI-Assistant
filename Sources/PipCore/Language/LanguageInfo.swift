import Foundation

public enum LanguageInfo {
    /// Whisper's language codes that aren't valid BCP-47/ISO codes on their own.
    private static let codeFixes: [String: String] = ["jw": "jv"]

    /// A human-readable name for a whisper language code, for the system prompt
    /// ("Always reply in the user's language: {name}") and the overlay.
    public static func englishName(for code: String) -> String {
        let fixed = codeFixes[code] ?? code
        return Locale(identifier: "en_US").localizedString(forLanguageCode: fixed) ?? code
    }

    /// Languages where whisper's code doesn't match what AVSpeechSynthesizer expects.
    private static let ttsFixes: [String: String] = [
        "zh": "zh-CN",
        "yue": "zh-HK",
        "jw": "jv",
        "no": "nb",
    ]

    /// Maps a whisper language code to the language tag AVSpeechSynthesisVoice uses.
    public static func ttsLanguage(for code: String) -> String {
        ttsFixes[code] ?? code
    }
}
