import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif
import PipCore

/// On-device text language detector (Apple `NaturalLanguage` on Apple platforms).
public enum TextLanguage {
    public static func hypotheses(_ text: String, preferred: [String]) -> [String: Double] {
        #if canImport(NaturalLanguage)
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
        #else
        return [:]
        #endif
    }
}

/// Speech -> text + language using `WhisperEngine` + `LanguageChooser` + `LanguageCheck`.
/// Provides both synchronous (CLI/test) and non-blocking async (app pipeline) APIs.
public final class SpeechRecognizer: Sendable {
    public static let modelFileName = "ggml-large-v3-turbo-q5_0.bin"
    public static let maxNoSpeechProb: Float = 0.6

    public let engine: WhisperEngine

    public init(modelPath: String = AppPaths.modelsDir().appendingPathComponent(SpeechRecognizer.modelFileName).path,
                threads: Int = 4) throws {
        engine = try WhisperEngine(modelPath: modelPath, threads: threads)
    }

    @discardableResult
    public func wake() -> Int {
        let started = ContinuousClock.now
        _ = try? engine.detectLanguage([Float](repeating: 0, count: Int(AudioClip.whisperSampleRate)))
        let d = ContinuousClock.now - started
        return Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    /// Non-blocking async wake-up (never blocks cooperative pool).
    @discardableResult
    public func wakeAsync() async -> Int {
        let started = ContinuousClock.now
        _ = try? await engine.detectLanguageAsync([Float](repeating: 0, count: Int(AudioClip.whisperSampleRate)))
        let d = ContinuousClock.now - started
        return Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    /// Synchronous recognition (for CLI `pipctl`).
    public func recognize(_ clip: AudioClip, preferred: [String], home: String? = nil) throws -> Transcript? {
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
        return finalize(text: text, noSpeech: noSpeech, confidence: confidence,
                        language: language, overridden: overridden, reason: reason,
                        probabilities: probabilities, preferred: preferred, started: started)
    }

    /// Non-blocking async recognition with cancellation checks between stages.
    public func recognizeAsync(_ clip: AudioClip, preferred: [String], home: String? = nil) async throws -> Transcript? {
        guard clip.duration >= 0.1 else { return nil }
        try Task.checkCancellation()
        let started = ContinuousClock.now
        let probabilities = try await engine.detectLanguageAsync(clip.samples)
        try Task.checkCancellation()
        let decision = LanguageChooser.decide(probabilities: probabilities, preferred: preferred)
        var language = decision.code
        var overridden = decision.overridden
        var reason: String?
        var (text, noSpeech, confidence) = try await engine.transcribeScoredAsync(clip.samples, language: language)
        try Task.checkCancellation()

        if let tryHome = LanguageCheck.homeLanguageToTry(probabilities: probabilities, chosen: language, home: home) {
            let second = try await engine.transcribeScoredAsync(clip.samples, language: tryHome)
            try Task.checkCancellation()
            if LanguageCheck.acceptsHomeTranscript(home: tryHome, text: second.text,
                                                   hypotheses: TextLanguage.hypotheses(second.text, preferred: preferred)) {
                (text, noSpeech, confidence, language, overridden, reason) =
                    (second.text, second.noSpeechProb, second.meanTokenProb, tryHome, true, "unsure→home")
            }
        }
        return finalize(text: text, noSpeech: noSpeech, confidence: confidence,
                        language: language, overridden: overridden, reason: reason,
                        probabilities: probabilities, preferred: preferred, started: started)
    }

    private func finalize(text: String, noSpeech: Float?, confidence: Float?,
                          language: String, overridden: Bool, reason: String?,
                          probabilities: [String: Float], preferred: [String],
                          started: ContinuousClock.Instant) -> Transcript? {
        var finalLang = language
        var finalOverridden = overridden
        var finalReason = reason
        if let written = LanguageCheck.textLanguage(current: finalLang, text: text,
                                                    hypotheses: TextLanguage.hypotheses(text, preferred: preferred),
                                                    preferred: preferred) {
            (finalLang, finalOverridden, finalReason) = (written, true, "text")
        }
        let elapsed = ContinuousClock.now - started
        let ms = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)

        guard !text.isEmpty else { return nil }
        if let noSpeech, noSpeech > Self.maxNoSpeechProb { return nil }

        let top = probabilities.sorted { $0.value > $1.value }.prefix(3).map { ($0.key, $0.value) }
        var t = Transcript(text: text, language: finalLang, overridden: finalOverridden,
                           noSpeechProb: noSpeech, topLanguages: Array(top), ms: ms)
        t.reason = finalReason
        t.confidence = confidence
        return t
    }
}
