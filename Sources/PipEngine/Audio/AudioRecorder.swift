import AVFoundation
import PipCore

public enum AudioRecorderError: Error, CustomStringConvertible {
    case noInputDevice
    public var description: String { "no microphone input available" }
}

/// Records the default microphone into memory as 16 kHz mono while the hotkey is held.
public final class AudioRecorder {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var currentLevel: Float = 0
    private var resampler: MonoResampler?
    private var running = false

    public init() {}

    /// Touches `AVAudioEngine.inputNode` once, off the main thread, as early as possible
    /// (right after microphone permission is granted). On this Mac the *first* access to
    /// `inputNode` in the whole process costs ~3.2s (CoreAudio/HAL session setup); every
    /// access after that, even on a different engine instance, is fast (~tens of ms).
    /// Without this, that cost lands inside the user's first real recording and can eat
    /// the entire hold, producing a clip Pip rejects as too short. Call this once, early;
    /// calling it again is harmless but pointless.
    public static func warmUp() {
        DispatchQueue.global(qos: .userInitiated).async {
            let started = ContinuousClock.now
            let probe = AVAudioEngine()
            _ = probe.inputNode.outputFormat(forBus: 0)
            PipLog.info("audio engine warm-up took \(Self.ms(ContinuousClock.now - started))ms")
        }
    }

    private static func ms(_ d: Duration) -> Int {
        Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    /// Level of the most recent buffer (RMS), for the overlay's meter.
    public var level: Float { lock.withLock { currentLevel } }

    public func start() throws {
        guard !running else { return }
        lock.withLock {
            samples.removeAll(keepingCapacity: true)
            currentLevel = 0
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw AudioRecorderError.noInputDevice }
        let resampler = try MonoResampler(from: format)
        self.resampler = resampler
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.append(buffer, using: resampler)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        running = true
    }

    /// Stops recording and returns everything captured since `start()`.
    public func stop() -> AudioClip {
        guard running else { return AudioClip(samples: []) }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        resampler = nil
        let captured = lock.withLock { samples }
        return AudioClip(samples: captured)
    }

    private func append(_ buffer: AVAudioPCMBuffer, using resampler: MonoResampler) {
        guard let converted = try? resampler.convert(buffer, endOfStream: false), !converted.isEmpty else { return }
        let level = AudioMath.rms(converted[...])
        lock.withLock {
            samples.append(contentsOf: converted)
            currentLevel = level
        }
    }
}
