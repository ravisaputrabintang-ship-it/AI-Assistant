import Foundation

/// Tracks ambient room noise floor via an asymmetric exponential moving average (EMA).
/// Drops quickly on quiet frames, rises slowly on steady fan/AC noise, and freezes during active speech or TTS.
public struct AdaptiveNoiseFloor: Equatable, Sendable {
    public private(set) var floorRMS: Float
    public let minFloor: Float
    public let maxFloor: Float

    public init(initialRMS: Float = 0.004, minFloor: Float = 0.002, maxFloor: Float = 0.05) {
        self.minFloor = minFloor
        self.maxFloor = maxFloor
        self.floorRMS = min(max(initialRMS, minFloor), maxFloor)
    }

    /// Updates the ambient noise estimate on a non-speech, non-TTS frame.
    public mutating func observeAmbient(_ rms: Float) {
        let clamped = min(max(rms, minFloor), maxFloor)
        let alpha: Float = clamped < floorRMS ? 0.25 : 0.04
        floorRMS = min(max(floorRMS + alpha * (clamped - floorRMS), minFloor), maxFloor)
    }

    /// Adaptive minimum mic RMS required to accept a VAD speech frame above ambient noise.
    public func speechRMSThreshold(sensitivity: Double) -> Float {
        let sens = Float(min(max(sensitivity, 0.1), 0.95))
        // Higher sensitivity lowers the multiplier above ambient noise floor (range ~1.6x to ~3.2x).
        let multiplier = 3.2 - (sens * 1.6)
        return max(0.006, min(0.08, floorRMS * multiplier))
    }
}

/// Outcome of evaluating one 80 ms audio frame against Pip's echo guard, audio ducking, and barge-in policy.
public enum DuckingDecision: Equatable, Sendable {
    /// Normal idle/listening mode — caller may run wake-word / command capture using `speechThresholdRMS`.
    case allowNormal(speechThresholdRMS: Float)
    /// Suppress mic frame (TTS active without barge-in, post-TTS room echo tail, or echo-only audio).
    case suppress
    /// Suspected user speech while TTS is active — smoothly duck TTS output volume to `gain` (e.g. 0.20).
    case duckTTS(gain: Float)
    /// Transient noise subsided before barge-in confirmation — smoothly restore TTS volume to `1.0`.
    case unduckTTS
    /// Confirmed human barge-in over active TTS — immediately stop TTS and transition to listening.
    case confirmBargeIn
}

/// Pure, deterministic state machine preventing TTS self-triggering while enabling smooth audio ducking and voice barge-in.
public struct AudioDuckingController: Equatable, Sendable {
    public static let postTTSEchoTailMs = 350
    /// Output levels below this count as "not measured".
    static let minMeasuredOutputRMS: Float = 0.005
    /// A measured output level times this is the loudest the speaker leak is assumed to get at the microphone.
    static let leakMargin: Float = 1.8
    /// Assumed leak when the output level is not measured.
    static let unmeasuredLeakRMS: Float = 0.2
    public static let duckingConfirmMs = 160      // 2 x 80 ms speech frames triggers smooth duck to 20%
    public static let bargeInConfirmMs = 320      // 4 x 80 ms sustained speech confirms barge-in stop
    public static let unduckSilenceMs = 240       // 3 x 80 ms silence after transient restores 100% volume
    public static let duckedGain: Float = 0.20

    public private(set) var noiseFloor = AdaptiveNoiseFloor()
    public private(set) var isDucked = false

    private var wasTTSActive = false
    private var echoTailUntilMs: Int = 0
    private var bargeSpeechMs: Int = 0
    private var duckSilenceMs: Int = 0

    public init() {}

    public mutating func reset() {
        isDucked = false
        wasTTSActive = false
        echoTailUntilMs = 0
        bargeSpeechMs = 0
        duckSilenceMs = 0
    }

    /// Evaluates one frame (`frameMs`, typically 80 ms) and returns the exact ducking / suppression decision.
    public mutating func evaluate(micRMS: Float,
                                  vadSpeechProb: Float,
                                  ttsActive: Bool,
                                  ttsOutputRMS: Float,
                                  nowMs: Int,
                                  frameMs: Int = 80,
                                  bargeInEnabled: Bool,
                                  duckingEnabled: Bool,
                                  sensitivity: Double) -> DuckingDecision {
        // Detect TTS transition from speaking -> finished and arm the room-echo tail guard.
        if wasTTSActive && !ttsActive {
            echoTailUntilMs = nowMs + Self.postTTSEchoTailMs
            bargeSpeechMs = 0
            duckSilenceMs = 0
            wasTTSActive = false
            if isDucked {
                isDucked = false
                return .unduckTTS
            }
        }
        wasTTSActive = ttsActive

        let vadThresh = Float(max(0.25, min(0.85, 1.0 - sensitivity * 0.6)))

        // 1. Active TTS playback: prevent self-triggering, or run two-stage audio ducking + barge-in.
        if ttsActive {
            guard bargeInEnabled else {
                bargeSpeechMs = 0
                return .suppress
            }
            // Adaptive echo-aware barge-in threshold: user voice must meaningfully exceed ambient + speaker leak.
            // Echo cancellation is off, so Pip's own voice reaches the microphone at about 0.1 RMS. When the
            // output level is not measured (the system voice), assume that much leak instead of none:
            // otherwise Pip hears itself, "interrupts" itself and answers its own words (2026-12-17).
            let echoLeak = ttsOutputRMS > Self.minMeasuredOutputRMS ? ttsOutputRMS * Self.leakMargin : Self.unmeasuredLeakRMS
            let bargeRMSThreshold = max(0.04, noiseFloor.floorRMS * 3.2, echoLeak)
            let strongVoice = micRMS >= bargeRMSThreshold && vadSpeechProb >= max(0.55, vadThresh)

            if strongVoice {
                bargeSpeechMs += frameMs
                duckSilenceMs = 0
                if bargeSpeechMs >= Self.bargeInConfirmMs {
                    isDucked = false
                    bargeSpeechMs = 0
                    duckSilenceMs = 0
                    return .confirmBargeIn
                }
                if duckingEnabled && !isDucked && bargeSpeechMs >= Self.duckingConfirmMs {
                    isDucked = true
                    return .duckTTS(gain: Self.duckedGain)
                }
                return .suppress
            } else {
                bargeSpeechMs = max(0, bargeSpeechMs - frameMs)
                if isDucked {
                    duckSilenceMs += frameMs
                    if duckSilenceMs >= Self.unduckSilenceMs {
                        isDucked = false
                        duckSilenceMs = 0
                        return .unduckTTS
                    }
                }
                return .suppress
            }
        }

        // 2. Post-TTS echo tail cooldown (prevents room reverberation right after Pip stops from waking Pip).
        if nowMs < echoTailUntilMs {
            return .suppress
        }

        // 3. Normal idle / listening mode: update ambient noise floor on quiet non-speech frames.
        if vadSpeechProb < vadThresh * 0.7 {
            noiseFloor.observeAmbient(micRMS)
        }
        return .allowNormal(speechThresholdRMS: noiseFloor.speechRMSThreshold(sensitivity: sensitivity))
    }
}
