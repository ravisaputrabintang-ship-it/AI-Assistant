/// Mono Float32 audio in memory. Pip always uses 16 kHz (what whisper expects).
public struct AudioClip: Sendable, Equatable {
    public static let whisperSampleRate = 16_000.0

    public var samples: [Float]
    public var sampleRate: Double

    public init(samples: [Float], sampleRate: Double = AudioClip.whisperSampleRate) {
        self.samples = samples
        self.sampleRate = sampleRate
    }

    public var duration: Double {
        sampleRate > 0 ? Double(samples.count) / sampleRate : 0
    }
}
