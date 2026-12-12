import AVFoundation
import PipCore

/// Speaks sentences as they arrive, in the voice that best fits the language.
/// Main thread only (AVSpeechSynthesizer isn't thread-safe).
@MainActor
public final class Speaker: NSObject, @preconcurrency AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private var queued = 0
    private var startedSinceIdle = false

    /// Fires when the first sentence after idle (or `stop`) starts playing.
    public var onFirstAudio: (() -> Void)?
    /// Fires when everything queued has been spoken.
    public var onFinished: (() -> Void)?

    public override init() {
        super.init()
        synth.delegate = self
    }

    public var isSpeaking: Bool { queued > 0 }

    public static func installedVoices() -> [(info: VoiceInfo, voice: AVSpeechSynthesisVoice)] {
        AVSpeechSynthesisVoice.speechVoices().map { v in
            (VoiceInfo(identifier: v.identifier, name: v.name, language: v.language,
                       quality: v.quality.rawValue,
                       isNovelty: VoiceRanker.isUnsuitable(identifier: v.identifier,
                                                           noveltyTrait: v.voiceTraits.contains(.isNoveltyVoice))),
             v)
        }
    }

    /// Best voice for a whisper language code. `missing` when no voice exists for that language
    /// (the system default is used then, and the user should be told).
    public func voice(for code: String) -> (voice: AVSpeechSynthesisVoice?, missing: Bool) {
        let tag = LanguageInfo.ttsLanguage(for: code)
        let all = Self.installedVoices()
        let region = Locale.current.region?.identifier
        if let best = VoiceRanker.best(for: tag, among: all.map(\.info), preferredRegion: region),
           let match = all.first(where: { $0.info == best }) {
            return (match.voice, false)
        }
        return (AVSpeechSynthesisVoice(language: nil), true)
    }

    public func enqueue(_ sentence: String, languageCode: String) {
        let u = AVSpeechUtterance(string: sentence)
        u.voice = voice(for: languageCode).voice
        u.rate = SpeechStyle.rate
        queued += 1
        synth.speak(u)
    }

    public func stop() {
        synth.stopSpeaking(at: .immediate)
        queued = 0
        startedSinceIdle = false
    }

    public func speechSynthesizer(_ s: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        if !startedSinceIdle {
            startedSinceIdle = true
            onFirstAudio?()
        }
    }

    public func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        queued = max(0, queued - 1)
        if queued == 0 {
            startedSinceIdle = false
            onFinished?()
        }
    }

    public func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        queued = max(0, queued - 1)
    }
}
