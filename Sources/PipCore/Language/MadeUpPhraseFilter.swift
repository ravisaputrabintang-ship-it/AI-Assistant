import Foundation

/// Whisper tends to "hear" stock phrases (YouTube outros, mostly) in near-silent audio.
/// A transcript is dropped only when it is exactly one of those phrases AND the clip was quiet,
/// so a real, clearly spoken "thank you" still gets through.
public enum MadeUpPhraseFilter {
    /// Below this RMS a clip is quiet. Real speech in the M3 tests measured 0.012–0.017;
    /// the clip whisper turned into "Thank you." measured 0.0073.
    public static let quietRMS: Float = 0.01

    static let phrases: Set<String> = [
        "thank you", "thank you very much", "thanks", "thanks for watching",
        "thank you for watching", "you", "bye", "bye bye",
        "subtitles by the amaraorg community",
        "terima kasih", "terima kasih telah menonton", "terima kasih sudah menonton",
        "ご視聴ありがとうございました", "ありがとうございました", "ありがとうございます",
    ]

    public static func isLikelyMadeUp(_ text: String, rms: Float) -> Bool {
        guard rms < quietRMS else { return false }
        return phrases.contains(normalize(text))
    }

    /// Whisper writes captions for audio that is not speech: "*Painless music*", "[Music]", "(upbeat music)",
    /// "♪", or just "-". Pip must not answer those. Seen on this Mac on 2026-12-13 ("*Painless music*", "-").
    /// Bracketed parts (`*…*`, `[…]`, `(…)`, `♪…♪`, and the fullwidth `（…）`, `［…］`, `【…】`) are removed first;
    /// a bracket that is never closed stays. The text is non-speech when what remains has no letters and no digits.
    /// Unlike `isLikelyMadeUp`, the loudness of the clip does not matter.
    public static func isNonSpeech(_ text: String) -> Bool {
        var rest = text
        for pattern in captionPatterns {
            rest = rest.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return !rest.unicodeScalars.contains { isLetterOrDigit($0) }
    }

    private static let captionPatterns = [
        "\\*[^*]*\\*", "\\[[^\\]]*\\]", "\\([^)]*\\)", "♪[^♪]*♪", "（[^）]*）", "［[^］]*］", "【[^】]*】",
    ]

    /// Unicode general categories: any letter (L*) or decimal digit (Nd).
    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber:
            true
        default:
            false
        }
    }

    static func normalize(_ text: String) -> String {
        let drop = CharacterSet.punctuationCharacters.union(.symbols)
        let kept = text.lowercased().unicodeScalars.filter { !drop.contains($0) }
        return String(String.UnicodeScalarView(kept))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
