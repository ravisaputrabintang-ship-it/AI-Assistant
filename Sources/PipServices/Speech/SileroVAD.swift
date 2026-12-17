import CWhisper
import Foundation
import PipCore

/// Injectable streaming VAD interface enabling deterministic wake-word & barge-in tests.
public protocol VADFrameScoring: Sendable {
    func speechProbability(forFrame samples: [Float]) -> Float
    func reset()
}

/// Streaming Silero VAD wrapper over Homebrew/bundled `whisper.cpp`'s native VAD C API
/// using `ggml-silero-v6.2.0.bin` (already downloaded by `setup.sh`).
/// `@unchecked Sendable`: all C calls run behind `queue` (dedicated serial queue).
public final class SileroVAD: VADFrameScoring, @unchecked Sendable {
    public static let modelFileName = "ggml-silero-v6.2.0.bin"

    private let vctx: OpaquePointer
    private let queue = DispatchQueue(label: "local.pip.vad", qos: .userInitiated)

    /// One thread by default: frames arrive every 80 ms, and a second OpenMP thread spins between them.
    public init?(modelPath: String = AppPaths.modelsDir().appendingPathComponent(SileroVAD.modelFileName).path,
                 threads: Int = 1) {
        guard FileManager.default.fileExists(atPath: modelPath) else { return nil }
        WhisperEngine.ensureBackendsLoaded()
        var params = whisper_vad_default_context_params()
        params.n_threads = Int32(max(1, threads))
        params.use_gpu = false // Silero VAD is ~0.9 MB; CPU runs in <1 ms without contending with Metal Whisper.
        guard let ctx = whisper_vad_init_from_file_with_params(modelPath, params) else {
            return nil
        }
        self.vctx = ctx
    }

    deinit {
        whisper_vad_free(vctx)
    }

    /// Evaluates one streaming audio frame (16 kHz mono Float32, e.g. 512 or 1280 samples)
    /// without resetting LSTM state. Returns max speech probability in `[0, 1]`.
    public func speechProbability(forFrame samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        return queue.sync {
            let ok = samples.withUnsafeBufferPointer { ptr in
                whisper_vad_detect_speech_no_reset(vctx, ptr.baseAddress, Int32(ptr.count))
            }
            guard ok else { return 0 }
            let n = Int(whisper_vad_n_probs(vctx))
            guard n > 0, let probs = whisper_vad_probs(vctx) else { return 0 }
            var peak: Float = 0
            for i in 0..<n {
                peak = max(peak, probs[i])
            }
            return peak
        }
    }

    /// Resets Silero LSTM hidden states between utterances.
    public func reset() {
        queue.sync {
            whisper_vad_reset_state(vctx)
        }
    }
}
