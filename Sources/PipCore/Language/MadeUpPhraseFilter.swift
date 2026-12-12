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

    static func normalize(_ text: String) -> String {
        let drop = CharacterSet.punctuationCharacters.union(.symbols)
        let kept = text.lowercased().unicodeScalars.filter { !drop.contains($0) }
        return String(String.UnicodeScalarView(kept))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
