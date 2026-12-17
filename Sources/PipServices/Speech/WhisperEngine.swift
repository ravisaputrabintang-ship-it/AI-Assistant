import CWhisper
import Foundation
import PipCore

public enum WhisperError: Error, CustomStringConvertible, Sendable {
    case modelMissing(String)
    case loadFailed(String)
    case melFailed
    case detectFailed
    case transcribeFailed(Int32)

    public var description: String {
        switch self {
        case .modelMissing(let p): return "whisper model not found at \(p) (run ./setup.sh)"
        case .loadFailed(let p): return "whisper could not load \(p)"
        case .melFailed: return "whisper could not compute the spectrogram"
        case .detectFailed: return "whisper language detection failed"
        case .transcribeFailed(let code): return "whisper transcription failed (code \(code))"
        }
    }
}

/// Thin wrapper over whisper.cpp's C API.
/// Uses a dedicated serial `DispatchQueue` instead of blocking `NSLock` inside Swift Concurrency tasks.
/// `@unchecked Sendable`: every C API access to `ctx` and `detectState` executes strictly on `queue`.
public final class WhisperEngine: @unchecked Sendable {
    private let ctx: OpaquePointer
    private let detectState: OpaquePointer
    private let threads: Int32
    private let vadModelPath: String?
    private let queue = DispatchQueue(label: "local.pip.whisper.engine", qos: .userInitiated)

    public static func silenceLogs() {
        whisper_log_set({ _, _, _ in }, nil)
    }

    /// Loads bundled ggml Metal/CPU backends inside `Pip.app/Contents/Frameworks` first if present,
    /// falling back to host Homebrew plugin search paths.
    private static let backendsLoaded: Void = {
        if let fwPath = Bundle.main.privateFrameworksPath,
           FileManager.default.fileExists(atPath: fwPath) {
            fwPath.withCString { ggml_backend_load_all_from_path($0) }
        }
        ggml_backend_load_all()
    }()

    public static func ensureBackendsLoaded() {
        _ = backendsLoaded
    }

    public static let detectionAudioContext: Int32 = 512
    public static let wakeAudioContext: Int32 = 512

    public init(modelPath: String, threads: Int = 4,
                vadModelPath: String? = AppPaths.modelsDir().appendingPathComponent(SileroVAD.modelFileName).path) throws {
        guard FileManager.default.fileExists(atPath: modelPath) else { throw WhisperError.modelMissing(modelPath) }
        _ = Self.backendsLoaded
        var cparams = whisper_context_default_params()
        cparams.use_gpu = true
        cparams.flash_attn = true
        guard let ctx = whisper_init_from_file_with_params(modelPath, cparams) else {
            throw WhisperError.loadFailed(modelPath)
        }
        guard let detectState = whisper_init_state(ctx) else {
            whisper_free(ctx)
            throw WhisperError.loadFailed(modelPath)
        }
        self.ctx = ctx
        self.detectState = detectState
        self.threads = Int32(threads)
        if let vadModelPath, FileManager.default.fileExists(atPath: vadModelPath) {
            self.vadModelPath = vadModelPath
        } else {
            self.vadModelPath = nil
        }
        primeDetectionState()
    }

    deinit {
        whisper_free_state(detectState)
        whisper_free(ctx)
    }

    private func primeDetectionState() {
        queue.sync {
            var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
            params.n_threads = threads
            params.audio_ctx = Self.detectionAudioContext
            params.no_timestamps = true
            params.single_segment = true
            params.print_progress = false
            params.print_realtime = false
            params.print_timestamps = false
            let silence = [Float](repeating: 0, count: Int(AudioClip.whisperSampleRate))
            _ = "en".withCString { lang -> Int32 in
                params.language = lang
                return silence.withUnsafeBufferPointer {
                    whisper_full_with_state(ctx, detectState, params, $0.baseAddress, Int32($0.count))
                }
            }
        }
    }

    /// Probability of every language whisper knows, from the first ~10 s of `samples` (16 kHz mono).
    public func detectLanguage(_ samples: [Float]) throws -> [String: Float] {
        try queue.sync {
            let melStatus = samples.withUnsafeBufferPointer {
                whisper_pcm_to_mel_with_state(ctx, detectState, $0.baseAddress, Int32($0.count), threads)
            }
            guard melStatus == 0 else { throw WhisperError.melFailed }
            var probs = [Float](repeating: 0, count: Int(whisper_lang_max_id()) + 1)
            let top = whisper_lang_auto_detect_with_state(ctx, detectState, 0, threads, &probs)
            guard top >= 0 else { throw WhisperError.detectFailed }
            var result: [String: Float] = [:]
            for (id, p) in probs.enumerated() where p > 0 {
                if let code = whisper_lang_str(Int32(id)) { result[String(cString: code)] = p }
            }
            return result
        }
    }

    /// Non-blocking async language detection (runs on `queue` without stalling cooperative threads).
    public func detectLanguageAsync(_ samples: [Float]) async throws -> [String: Float] {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    let melStatus = samples.withUnsafeBufferPointer {
                        whisper_pcm_to_mel_with_state(self.ctx, self.detectState, $0.baseAddress, Int32($0.count), self.threads)
                    }
                    guard melStatus == 0 else { throw WhisperError.melFailed }
                    var probs = [Float](repeating: 0, count: Int(whisper_lang_max_id()) + 1)
                    let top = whisper_lang_auto_detect_with_state(self.ctx, self.detectState, 0, self.threads, &probs)
                    guard top >= 0 else { throw WhisperError.detectFailed }
                    var result: [String: Float] = [:]
                    for (id, p) in probs.enumerated() where p > 0 {
                        if let code = whisper_lang_str(Int32(id)) { result[String(cString: code)] = p }
                    }
                    cont.resume(returning: result)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public func transcribe(_ samples: [Float], language: String,
                           audioContext: Int32 = 0) throws -> (text: String, noSpeechProb: Float?) {
        let r = try transcribeScored(samples, language: language, audioContext: audioContext)
        return (r.text, r.noSpeechProb)
    }

    public func transcribeScored(_ samples: [Float], language: String, audioContext: Int32 = 0) throws
        -> (text: String, noSpeechProb: Float?, meanTokenProb: Float?) {
        try queue.sync {
            try self.runTranscribeLocked(samples, language: language, audioContext: audioContext, useVAD: audioContext == 0)
        }
    }

    /// Non-blocking async transcription on the dedicated Whisper queue.
    public func transcribeScoredAsync(_ samples: [Float], language: String, audioContext: Int32 = 0) async throws
        -> (text: String, noSpeechProb: Float?, meanTokenProb: Float?) {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    let out = try self.runTranscribeLocked(samples, language: language, audioContext: audioContext, useVAD: audioContext == 0)
                    cont.resume(returning: out)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Fast short-window transcription (~650 ms on M1; below 512 frames the text turns into repeated garbage) with wake-phrase prompt biasing (`"Pip, Hello Pip"`)
    /// and tight `single_segment` + `max_tokens = 16` bounds to confirm wake phrases quickly at low CPU.
    public func transcribeWakeWindowAsync(_ samples: [Float],
                                          phrases: [String] = PipSettings.defaultWakePhrases) async -> String? {
        let promptHint = phrases.isEmpty ? "Pip, Hello Pip." : (phrases.joined(separator: ", ") + ".")
        return await withCheckedContinuation { cont in
            queue.async {
                let res = try? self.runTranscribeLocked(
                    samples,
                    language: "en",
                    audioContext: Self.wakeAudioContext,
                    useVAD: false,
                    singleSegment: true,
                    maxTokens: 16,
                    initialPrompt: promptHint
                )
                cont.resume(returning: res?.text)
            }
        }
    }

    private func runTranscribeLocked(_ samples: [Float],
                                     language: String,
                                     audioContext: Int32,
                                     useVAD: Bool,
                                     singleSegment: Bool = false,
                                     maxTokens: Int32 = 0,
                                     initialPrompt: String? = nil) throws
        -> (text: String, noSpeechProb: Float?, meanTokenProb: Float?) {
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = threads
        params.audio_ctx = audioContext
        params.translate = false
        params.no_context = true
        params.no_timestamps = true
        params.single_segment = singleSegment
        params.max_tokens = maxTokens
        params.print_special = false
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.suppress_blank = true
        params.detect_language = false

        func runWithPrompt(_ promptPtr: UnsafePointer<CChar>?) -> Int32 {
            params.initial_prompt = promptPtr
            return language.withCString { lang in
                params.language = lang
                if useVAD, let vadPath = self.vadModelPath {
                    return vadPath.withCString { vadC in
                        params.vad = true
                        params.vad_model_path = vadC
                        params.vad_params = whisper_vad_default_params()
                        return samples.withUnsafeBufferPointer {
                            whisper_full(self.ctx, params, $0.baseAddress, Int32($0.count))
                        }
                    }
                } else {
                    return samples.withUnsafeBufferPointer {
                        whisper_full(self.ctx, params, $0.baseAddress, Int32($0.count))
                    }
                }
            }
        }

        let status: Int32
        if let initialPrompt, !initialPrompt.isEmpty {
            status = initialPrompt.withCString { runWithPrompt($0) }
        } else {
            status = runWithPrompt(nil)
        }
        guard status == 0 else { throw WhisperError.transcribeFailed(status) }

        var text = ""
        var noSpeech: Float?
        var pSum: Float = 0
        var pCount = 0
        let eot = whisper_token_eot(ctx)
        for i in 0..<whisper_full_n_segments(ctx) {
            if let seg = whisper_full_get_segment_text(ctx, i) { text += String(cString: seg) }
            let p = whisper_full_get_segment_no_speech_prob(ctx, i)
            noSpeech = min(noSpeech ?? p, p)
            for t in 0..<whisper_full_n_tokens(ctx, i) where whisper_full_get_token_id(ctx, i, t) < eot {
                pSum += whisper_full_get_token_p(ctx, i, t)
                pCount += 1
            }
        }
        return (text.trimmingCharacters(in: .whitespacesAndNewlines), noSpeech,
                pCount > 0 ? pSum / Float(pCount) : nil)
    }
}
