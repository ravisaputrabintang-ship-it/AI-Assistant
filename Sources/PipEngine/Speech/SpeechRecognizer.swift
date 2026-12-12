import Foundation
import PipCore

/// Speech → text + language, the way Pip uses it:
/// detect the language, settle it against the user's languages, then transcribe with it fixed.
/// @unchecked Sendable: its only state is the lock-protected WhisperEngine.
public final class SpeechRecognizer: @unchecked Sendable {
    public static let modelFileName = "ggml-large-v3-turbo-q5_0.bin"
    /// Above this, whisper thinks the clip is mostly not speech; Pip ignores it.
    public static let maxNoSpeechProb: Float = 0.6

    private let engine: WhisperEngine

    public init(modelPath: String = AppPaths.modelsDir().appendingPathComponent(SpeechRecognizer.modelFileName).path,
                threads: Int = 4) throws {
        engine = try WhisperEngine(modelPath: modelPath, threads: threads)
    }

    /// Runs whisper's encoder on 1 s of silence, so weights macOS swapped out while Pip sat idle
    /// come back while the user is still talking. Returns how long it took (ms).
    @discardableResult
    public func wake() -> Int {
        let started = ContinuousClock.now
        _ = try? engine.detectLanguage([Float](repeating: 0, count: Int(AudioClip.whisperSampleRate)))
        let d = ContinuousClock.now - started
        return Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    /// Returns nil when there's nothing worth answering (no text, or whisper thinks it isn't speech).
    ///
    /// `home` is the user's main language (see `LanguageCheck.homeLanguage`). Two second opinions
    /// on whisper's sound-based guess (see `LanguageCheck`): when whisper is unsure, the clip is
    /// transcribed again in `home`; and the written text's own language wins when it is clear.
    public func recognize(_ clip: AudioClip, preferred: [String], home: String? = nil) throws -> Transcript? {
        // whisper fails on an empty buffer; anything under 0.1 s has nothing to say anyway.
        guard clip.duration >= 0.1 else { return nil }
        let started = ContinuousClock.now
        let probabilities = try engine.detectLanguage(clip.samples)
        let decision = LanguageChooser.decide(probabilities: probabilities, preferred: preferred)
        var language = decision.code
        var overridden = decision.overridden
        var reason: String?
        var (text, noSpeech, confidence) = try engine.transcribeScored(clip.samples, language: language)

        if let tryHome = LanguageCheck.homeLanguageToTry(probabilities: probabilities, chosen: language, home: home) {
            let second = try engine.transcribeScored(clip.samples, language: tryHome)
            if LanguageCheck.acceptsHomeTranscript(home: tryHome, text: second.text,
                                                   hypotheses: TextLanguage.hypotheses(second.text, preferred: preferred)) {
                (text, noSpeech, confidence, language, overridden, reason) =
                    (second.text, second.noSpeechProb, second.meanTokenProb, tryHome, true, "unsure→home")
            }
        }
        if let written = LanguageCheck.textLanguage(current: language, text: text,
                                                    hypotheses: TextLanguage.hypotheses(text, preferred: preferred),
                                                    preferred: preferred) {
            (language, overridden, reason) = (written, true, "text")
        }
        let elapsed = ContinuousClock.now - started
        let ms = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)

        guard !text.isEmpty else { return nil }
        if let noSpeech, noSpeech > Self.maxNoSpeechProb { return nil }

        let top = probabilities.sorted { $0.value > $1.value }.prefix(3).map { ($0.key, $0.value) }
        var t = Transcript(text: text, language: language, overridden: overridden,
                           noSpeechProb: noSpeech, topLanguages: Array(top), ms: ms)
        t.reason = reason
        t.confidence = confidence
        return t
    }
}
