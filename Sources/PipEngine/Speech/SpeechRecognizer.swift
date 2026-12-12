import Foundation
import PipCore

/// Speech → text + language, the way Pip uses it:
/// detect the language, settle it against the user's languages, then transcribe with it fixed.
public final class SpeechRecognizer {
    public static let modelFileName = "ggml-large-v3-turbo-q5_0.bin"
    /// Above this, whisper thinks the clip is mostly not speech; Pip ignores it.
    public static let maxNoSpeechProb: Float = 0.6

    private let engine: WhisperEngine

    public init(modelPath: String = AppPaths.modelsDir().appendingPathComponent(SpeechRecognizer.modelFileName).path,
                threads: Int = 4) throws {
        engine = try WhisperEngine(modelPath: modelPath, threads: threads)
    }

    /// Returns nil when there's nothing worth answering (no text, or whisper thinks it isn't speech).
    public func recognize(_ clip: AudioClip, preferred: [String]) throws -> Transcript? {
        // whisper fails on an empty buffer; anything under 0.1 s has nothing to say anyway.
        guard clip.duration >= 0.1 else { return nil }
        let started = ContinuousClock.now
        let probabilities = try engine.detectLanguage(clip.samples)
        let decision = LanguageChooser.decide(probabilities: probabilities, preferred: preferred)
        let (text, noSpeech) = try engine.transcribe(clip.samples, language: decision.code)
        let elapsed = ContinuousClock.now - started
        let ms = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)

        guard !text.isEmpty else { return nil }
        if let noSpeech, noSpeech > Self.maxNoSpeechProb { return nil }

        let top = probabilities.sorted { $0.value > $1.value }.prefix(3).map { ($0.key, $0.value) }
        return Transcript(text: text, language: decision.code, overridden: decision.overridden,
                          noSpeechProb: noSpeech, topLanguages: Array(top), ms: ms)
    }
}
