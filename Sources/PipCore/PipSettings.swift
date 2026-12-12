import Foundation

/// The push-to-talk key combination.
public enum HotkeyChoice: String, CaseIterable, Sendable {
    case optionSpace          // ⌥Space (default)
    case controlOptionSpace   // ⌃⌥Space (fallback)

    public var displayName: String {
        switch self {
        case .optionSpace: return "⌥Space"
        case .controlOptionSpace: return "⌃⌥Space"
        }
    }
}

/// User settings, stored in UserDefaults.
public final class PipSettings {
    private let defaults: UserDefaults

    private enum Key {
        static let debugMode = "debugMode"
        static let model = "model"
        static let preferredLanguages = "preferredLanguages"
        static let hotkey = "hotkey"
        static let allowInternet = "allowInternet"
        static let geminiModel = "geminiModel"
    }

    public static let defaultModel = "qwen3-vl:2b-instruct"
    public static let defaultLanguages = ["en", "id", "ja"]
    public static let defaultGeminiModel = "gemini-3.5-flash-lite"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// When on, transcripts and replies are logged, and clips and screenshots are saved to `AppPaths.debugDir`.
    public var debugMode: Bool {
        get { defaults.bool(forKey: Key.debugMode) }
        set { defaults.set(newValue, forKey: Key.debugMode) }
    }

    /// The Ollama model tag.
    public var model: String {
        get { defaults.string(forKey: Key.model) ?? Self.defaultModel }
        set { defaults.set(newValue, forKey: Key.model) }
    }

    /// Whisper language codes the user speaks, used to settle close language guesses.
    public var preferredLanguages: [String] {
        get { defaults.stringArray(forKey: Key.preferredLanguages) ?? Self.defaultLanguages }
        set { defaults.set(newValue, forKey: Key.preferredLanguages) }
    }

    public var hotkey: HotkeyChoice {
        get { defaults.string(forKey: Key.hotkey).flatMap(HotkeyChoice.init(rawValue:)) ?? .optionSpace }
        set { defaults.set(newValue.rawValue, forKey: Key.hotkey) }
    }

    /// Whether Pip may use the internet (Gemini). Off by default; never stored with the key.
    public var allowInternet: Bool {
        get { defaults.bool(forKey: Key.allowInternet) }
        set { defaults.set(newValue, forKey: Key.allowInternet) }
    }

    /// The Gemini model id.
    public var geminiModel: String {
        get { defaults.string(forKey: Key.geminiModel) ?? Self.defaultGeminiModel }
        set { defaults.set(newValue, forKey: Key.geminiModel) }
    }
}
