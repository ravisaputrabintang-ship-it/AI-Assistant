/// What speech-to-text produced for one clip.
public struct Transcript: Sendable, Equatable {
    public var text: String
    public var language: String
    public var overridden: Bool
    public var noSpeechProb: Float?
    public var topLanguages: [(String, Float)]
    public var ms: Int
    /// Why the language differs from whisper's guess, if it does ("text", "unsure→home"); for the log.
    public var reason: String?
    /// Whisper's mean probability for the words it chose (0–1); low means it was unsure what it heard.
    public var confidence: Float?

    public init(text: String, language: String, overridden: Bool, noSpeechProb: Float?,
                topLanguages: [(String, Float)], ms: Int) {
        self.text = text
        self.language = language
        self.overridden = overridden
        self.noSpeechProb = noSpeechProb
        self.topLanguages = topLanguages
        self.ms = ms
    }

    public static func == (lhs: Transcript, rhs: Transcript) -> Bool {
        lhs.text == rhs.text && lhs.language == rhs.language && lhs.overridden == rhs.overridden
            && lhs.noSpeechProb == rhs.noSpeechProb && lhs.ms == rhs.ms && lhs.reason == rhs.reason && lhs.confidence == rhs.confidence
            && lhs.topLanguages.elementsEqual(rhs.topLanguages, by: { $0.0 == $1.0 && $0.1 == $1.1 })
    }
}
