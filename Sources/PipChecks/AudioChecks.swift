import Foundation
import PipCore
import PipEngine

enum AudioChecks {
    static let rate = 16_000.0

    static func tone(seconds: Double, amplitude: Float = 0.3, hz: Double = 440) -> [Float] {
        let n = Int(seconds * rate)
        return (0..<n).map { amplitude * Float(sin(2 * Double.pi * hz * Double($0) / rate)) }
    }

    static func silence(seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * rate))
    }

    static func run() {
        Harness.run("AudioMath") {
            expectNear(Double(AudioMath.rms([0.5, -0.5][...])), 0.5, tol: 1e-6, "rmsOfSquare")
            expectEqual(AudioMath.rms([Float]()[...]), 0, "rmsOfEmpty")

            let padded = AudioClip(samples: silence(seconds: 1) + tone(seconds: 0.5) + silence(seconds: 1),
                                   sampleRate: rate)
            let trimmed = AudioMath.trimSilence(padded)
            expectNear(trimmed.duration, 0.8, tol: 0.03, "trimKeepsSpeech")
            expectEqual(AudioMath.trimSilence(AudioClip(samples: silence(seconds: 1), sampleRate: rate)).samples.count,
                        0, "trimAllSilence")
        }

        Harness.run("AudioGate") {
            expectEqual(AudioGate.verdict(AudioClip(samples: tone(seconds: 0.3), sampleRate: rate)),
                        .tooShort, "gateRejectsShortAndQuiet short")
            expectEqual(AudioGate.verdict(AudioClip(samples: silence(seconds: 1), sampleRate: rate)),
                        .tooQuiet, "gateRejectsShortAndQuiet quiet")
            expectEqual(AudioGate.verdict(AudioClip(samples: tone(seconds: 1), sampleRate: rate)),
                        .accept, "gateAcceptsSpeechLikeTone")

            // Real case from 2026-12-12: 0.65 s, rms 0.0066 passed the gate, but trimming left
            // nothing, and whisper got an empty clip. Judging the trimmed clip catches it.
            let faint = AudioClip(samples: tone(seconds: 0.65, amplitude: 0.0093), sampleRate: rate)
            expectEqual(AudioGate.verdict(raw: faint, trimmed: AudioMath.trimSilence(faint)),
                        .tooQuiet, "gateRejectsEmptyAfterTrim")
            let tap = AudioClip(samples: tone(seconds: 0.2), sampleRate: rate)
            expectEqual(AudioGate.verdict(raw: tap, trimmed: AudioMath.trimSilence(tap)),
                        .tooShort, "gateTapIsTooShort")
            let speech = AudioClip(samples: silence(seconds: 0.5) + tone(seconds: 1) + silence(seconds: 0.5),
                                   sampleRate: rate)
            expectEqual(AudioGate.verdict(raw: speech, trimmed: AudioMath.trimSilence(speech)),
                        .accept, "gateAcceptsPaddedSpeech")
        }

        Harness.run("AudioFileIO") {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("pip-check-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: url) }
            try AudioFileIO.writeWAV(AudioClip(samples: tone(seconds: 0.5), sampleRate: rate), to: url)
            let loaded = try AudioFileIO.load(url)
            expectNear(loaded.duration, 0.5, tol: 0.01, "wavRoundTrip duration")
            expectEqual(loaded.sampleRate, rate, "wavRoundTrip sampleRate")
            expectNear(Double(AudioMath.rms(loaded.samples[...])), 0.3 / 2.0.squareRoot(), tol: 0.01,
                       "wavRoundTrip level")

            // 48 kHz input (typical microphone rate) must come out as 16 kHz, same length.
            let url48 = FileManager.default.temporaryDirectory
                .appendingPathComponent("pip-check-48k-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: url48) }
            let n = 48_000
            let tone48 = (0..<n).map { 0.3 * Float(sin(2 * Double.pi * 440 * Double($0) / 48_000)) }
            try AudioFileIO.writeWAV(AudioClip(samples: tone48, sampleRate: 48_000), to: url48)
            let resampled = try AudioFileIO.load(url48)
            expectEqual(resampled.sampleRate, rate, "resample48k sampleRate")
            expectNear(resampled.duration, 1.0, tol: 0.01, "resample48k duration")
            expectNear(Double(AudioMath.rms(resampled.samples[...])), 0.3 / 2.0.squareRoot(), tol: 0.02,
                       "resample48k level")
        }
    }
}
