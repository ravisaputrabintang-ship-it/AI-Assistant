public enum AudioMath {
    /// Root mean square level (0 for an empty slice).
    public static func rms(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot()
    }

    /// Cuts leading and trailing silence, measured in 20 ms frames, keeping
    /// `padding` seconds on each side. Returns an empty clip if every frame is silent.
    public static func trimSilence(_ clip: AudioClip, threshold: Float = 0.01, padding: Double = 0.15) -> AudioClip {
        let frame = max(1, Int(clip.sampleRate * 0.02))
        let s = clip.samples
        var first: Int?
        var last: Int?
        var start = 0
        while start < s.count {
            let end = min(start + frame, s.count)
            if rms(s[start..<end]) >= threshold {
                if first == nil { first = start }
                last = end
            }
            start = end
        }
        guard let first, let last else { return AudioClip(samples: [], sampleRate: clip.sampleRate) }
        let pad = Int(padding * clip.sampleRate)
        let lo = max(0, first - pad)
        let hi = min(s.count, last + pad)
        return AudioClip(samples: Array(s[lo..<hi]), sampleRate: clip.sampleRate)
    }
}

/// Decides whether a recording is worth sending to speech-to-text.
public enum AudioGate {
    public enum Verdict: String, Sendable, Equatable {
        case accept, tooShort, tooQuiet
    }

    public static func verdict(_ clip: AudioClip, minDuration: Double = 0.4, minRMS: Float = 0.005) -> Verdict {
        if clip.duration < minDuration { return .tooShort }
        if AudioMath.rms(clip.samples[...]) < minRMS { return .tooQuiet }
        return .accept
    }

    /// What the app uses: a short hold is "too short"; a long enough hold whose speech
    /// trims down to almost nothing is "too quiet" (nothing worth sending to whisper).
    public static func verdict(raw: AudioClip, trimmed: AudioClip, minDuration: Double = 0.4,
                               minRMS: Float = 0.005, minSpeech: Double = 0.25) -> Verdict {
        let first = verdict(raw, minDuration: minDuration, minRMS: minRMS)
        guard first == .accept else { return first }
        return trimmed.duration < minSpeech ? .tooQuiet : .accept
    }
}
