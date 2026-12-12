import CWhisper
import Foundation
import PipCore

public enum WhisperError: Error, CustomStringConvertible {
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

/// Thin wrapper over whisper.cpp's C API (Homebrew libwhisper 1.9.6).
/// One context, used from one call at a time: whisper_full on a shared context isn't thread-safe.
/// @unchecked Sendable: every call into whisper holds `lock`.
public final class WhisperEngine: @unchecked Sendable {
    private let ctx: OpaquePointer
    private let threads: Int32
    private let lock = NSLock()

    /// Silences whisper.cpp's own stderr logging (model load chatter, timings).
    public static func silenceLogs() {
        whisper_log_set({ _, _, _ in }, nil)
    }

    /// Homebrew's ggml ships its CPU and Metal backends as plug-ins (libexec/libggml-*.so) that
    /// must be loaded before the first context, or whisper_init aborts with GGML_ASSERT(device).
    /// whisper-cli does the same. A static let runs this once per process, thread-safely.
    private static let backendsLoaded: Void = ggml_backend_load_all()

    /// Encoder window for language detection only: 512 frames ≈ the first 10 s of speech.
    /// Measured 2026-12-12 (M1, large-v3-turbo q5_0): detection 2.1 s → 0.6 s, language right on all
    /// 8 test clips (en/id/ja, 1.8–12.8 s, plus 2 real recordings). Transcription keeps the full
    /// window: the same short window there made 12.7–12.8 s id/ja clips loop for 8–16 s.
    public static let detectionAudioContext: Int32 = 512

    /// Language detection runs on its own whisper state. whisper_lang_auto_detect has no window
    /// parameter; it reuses the window of the last whisper_full on that state. Priming this state
    /// once with audio_ctx = 512 keeps detection short without touching transcription's state.
    /// If a future whisper.cpp stops carrying that setting, detection gets slower, not wrong
    /// (`pipctl stt-profile` shows it).
    private let detectState: OpaquePointer

    public init(modelPath: String, threads: Int = 4) throws {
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
        primeDetectionState()
    }

    deinit {
        whisper_free_state(detectState)
        whisper_free(ctx)
    }

    /// One short whisper_full on 1 s of silence: sets the detection state's window and warms Metal.
    private func primeDetectionState() {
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

    /// Probability of every language whisper knows, from the first ~10 s of `samples` (16 kHz mono).
    public func detectLanguage(_ samples: [Float]) throws -> [String: Float] {
        lock.lock(); defer { lock.unlock() }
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

    /// Transcribes with the language fixed (no second detection pass).
    /// `noSpeechProb` is the lowest no-speech probability across segments (nil if there were none).
    /// `audioContext` 0 = whisper's full 30 s window (1500 frames); smaller values encode less
    /// audio and run faster, at some accuracy risk. Exposed for measurement (pipctl stt --audio-ctx).
    public func transcribe(_ samples: [Float], language: String,
                           audioContext: Int32 = 0) throws -> (text: String, noSpeechProb: Float?) {
        let r = try transcribeScored(samples, language: language, audioContext: audioContext)
        return (r.text, r.noSpeechProb)
    }

    /// Like `transcribe`, plus the mean probability of the text tokens whisper chose (0–1).
    public func transcribeScored(_ samples: [Float], language: String, audioContext: Int32 = 0) throws
        -> (text: String, noSpeechProb: Float?, meanTokenProb: Float?) {
        lock.lock(); defer { lock.unlock() }
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = threads
        params.audio_ctx = audioContext
        params.translate = false
        params.no_context = true
        params.no_timestamps = true
        params.single_segment = false
        params.print_special = false
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.suppress_blank = true
        params.detect_language = false

        let status: Int32 = language.withCString { lang in
            params.language = lang
            return samples.withUnsafeBufferPointer {
                whisper_full(ctx, params, $0.baseAddress, Int32($0.count))
            }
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
