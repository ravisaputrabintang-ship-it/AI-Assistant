/// How Pip's voice sounds, apart from which voice is chosen (VoiceRanker picks that).
public enum SpeechStyle {
    /// AVSpeechUtterance rate. The macOS default is 0.5; the scale is not linear.
    /// Measured 12/12 with AVSpeechSynthesizer.write (no audio played), same sentence each:
    /// 0.500 → en 7.33 s, id 8.27 s; 0.525 → en 6.53 s, id 7.37 s (about 11% shorter, "a little faster");
    /// 0.530 was already 15% shorter and 0.550 23% shorter.
    public static let rate: Float = 0.525
}
