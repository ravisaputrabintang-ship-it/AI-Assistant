/// A speech voice, as AVSpeechSynthesisVoice describes it (kept free of AVFoundation for checks).
public struct VoiceInfo: Equatable, Sendable {
    public var identifier: String
    public var name: String
    /// BCP-47 tag, e.g. "id-ID".
    public var language: String
    /// 1 default, 2 enhanced, 3 premium.
    public var quality: Int
    /// Fun voices (Grandma, Bubbles, Whisper…) that shouldn't read answers.
    public var isNovelty: Bool

    public init(identifier: String, name: String, language: String, quality: Int, isNovelty: Bool) {
        self.identifier = identifier
        self.name = name
        self.language = language
        self.quality = quality
        self.isNovelty = isNovelty
    }
}

public enum VoiceRanker {
    /// Novelty voices, plus the Eloquence voices (Eddy, Grandma, Rocko…), which on macOS 27
    /// don't carry the novelty trait but sound robotic for answers.
    public static func isUnsuitable(identifier: String, noveltyTrait: Bool) -> Bool {
        noveltyTrait || identifier.contains(".eloquence.")
    }

    /// Same-quality tiebreak, from listening-quality order on macOS 27: 2 compact (and other
    /// modern voices), 1 super-compact, 0 legacy MacinTalk (com.apple.speech.synthesis.voice.*).
    static func family(_ identifier: String) -> Int {
        if identifier.hasPrefix("com.apple.speech.synthesis.voice.") { return 0 }
        if identifier.contains("super-compact") { return 1 }
        return 2
    }

    /// Labels verified 2026-12-12 in macOS 27.2's own strings (AccessibilitySettings, VoiceBankingUI).
    public static func missingVoiceMessage(languageName: String) -> String {
        "No \(languageName) voice is installed. Add one in System Settings → Accessibility → Spoken Content → System voice → Manage Voices…"
    }

    /// Best voice for a language code ("id", "ja", "zh-CN"…): same primary language, no novelty
    /// voices; highest quality first, then the preferred region, then name.
    /// A region in `code` (zh-CN) counts as the preferred region.
    public static func best(for code: String, among voices: [VoiceInfo], preferredRegion: String?) -> VoiceInfo? {
        let parts = code.split(separator: "-").map(String.init)
        guard let primary = parts.first?.lowercased() else { return nil }
        let region = (parts.count > 1 ? parts[1] : preferredRegion)?.uppercased()

        func split(_ tag: String) -> (String, String?) {
            let p = tag.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
            return (p.first?.lowercased() ?? "", p.count > 1 ? p[1].uppercased() : nil)
        }

        return voices
            .filter { !$0.isNovelty && split($0.language).0 == primary }
            .sorted { a, b in
                if a.quality != b.quality { return a.quality > b.quality }
                // Same quality: modern compact > super-compact > legacy MacinTalk (Fred, Kathy…).
                let af = family(a.identifier), bf = family(b.identifier)
                if af != bf { return af > bf }
                let am = split(a.language).1 == region, bm = split(b.language).1 == region
                if am != bm { return am }
                return a.name < b.name
            }
            .first
    }
}
