import Foundation

/// Curated metadata describing a Gemini 3.8 Neural TTS preset voice.
public struct NeuralVoiceOption: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let tone: String

    public init(name: String, tone: String) {
        self.id = name
        self.name = name
        self.tone = tone
    }

    public var displayLabel: String { "\(name) — \(tone)" }
}

/// Unified TTS configuration passed to both Neural TTS (Gemini 3.8 Flash-Lite) and OS System TTS fallback.
/// Exposes clean configuration hooks for voice selection, speaking speed (`0.75x–1.50x`), output volume (`0–1`),
/// ducking, style prompt, and custom pronunciation overrides.
public struct TTSConfig: Equatable, Sendable {
    public static let minSpeed: Float = 0.75
    public static let maxSpeed: Float = 1.50
    public static let defaultSpeed: Float = 1.0
    public static let defaultVolume: Float = 0.95
    public static let defaultStylePrompt = "natural, warm, clear, and concise"

    public var provider: TTSProviderChoice
    public var voiceName: String
    public var speakingSpeed: Float
    public var volume: Float
    public var stylePrompt: String
    public var duckingEnabled: Bool
    public var pronunciationOverrides: [String: String]

    public init(provider: TTSProviderChoice = .auto,
                voiceName: String = PipSettings.defaultGeminiVoice,
                speakingSpeed: Float = TTSConfig.defaultSpeed,
                volume: Float = TTSConfig.defaultVolume,
                stylePrompt: String = TTSConfig.defaultStylePrompt,
                duckingEnabled: Bool = true,
                pronunciationOverrides: [String: String] = [:]) {
        self.provider = provider
        self.voiceName = voiceName.isEmpty ? PipSettings.defaultGeminiVoice : voiceName
        self.speakingSpeed = min(max(speakingSpeed, Self.minSpeed), Self.maxSpeed)
        self.volume = min(max(volume, 0.0), 1.0)
        self.stylePrompt = stylePrompt.isEmpty ? Self.defaultStylePrompt : stylePrompt
        self.duckingEnabled = duckingEnabled
        self.pronunciationOverrides = pronunciationOverrides
    }

    /// Maps intuitive speed multiplier (`0.75x ... 1.50x`) to macOS `AVSpeechUtterance.rate` (`0.42 ... 0.62`,
    /// centered at `SpeechStyle.rate = 0.525` for `1.0x`).
    public var avSpeechRate: Float {
        let clamped = min(max(speakingSpeed, Self.minSpeed), Self.maxSpeed)
        let delta = clamped - 1.0 // -0.25 ... +0.50
        let mapped: Float
        if delta >= 0 {
            mapped = SpeechStyle.rate + (delta / 0.50) * (0.62 - SpeechStyle.rate)
        } else {
            mapped = SpeechStyle.rate + (delta / 0.25) * (SpeechStyle.rate - 0.42)
        }
        return min(max(mapped, 0.38), 0.66)
    }

    /// Enhances Gemini's `speech_metadata.style` with natural pacing cues at higher/lower speed multipliers
    /// (complementing real-time pitch-preserving `AVAudioUnitTimePitch` playback rate).
    public var effectiveGeminiStyle: String {
        if speakingSpeed >= 1.25 {
            return "\(stylePrompt), speaking briskly"
        } else if speakingSpeed <= 0.85 {
            return "\(stylePrompt), speaking unhurriedly and clearly"
        }
        return stylePrompt
    }
}
