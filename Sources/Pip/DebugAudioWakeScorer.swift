import Foundation
import PipEngine

/// In Debug Mode, keeps each wake window as a WAV so a missed wake can be replayed with `pipctl wake`.
struct DebugAudioWakeScorer: WakeWordScorer {
    let base: any WakeWordScorer
    let enabled: @Sendable () -> Bool

    func detectWake(in samples: [Float], phrases: [String], sensitivity: Double) async -> WakePhraseMatcher.MatchResult? {
        if enabled() {
            let name = "wake-\(Int(Date().timeIntervalSince1970 * 1000)).wav"
            try? AudioFileIO.writeWAV(AudioClip(samples: samples), to: AppPaths.debugDir().appendingPathComponent(name))
        }
        return await base.detectWake(in: samples, phrases: phrases, sensitivity: sensitivity)
    }
}
