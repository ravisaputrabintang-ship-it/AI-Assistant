import Foundation

/// The push-to-talk key combination.
public enum HotkeyChoice: String, CaseIterable, Sendable {
    case optionSpace          // ⌥Space (default)
    case controlOptionSpace   // ⌃⌥Space (fallback)
    case commandShiftSpace    // ⌘⇧Space (extra option)
    case custom               // User-recorded shortcut

    public var displayName: String {
        switch self {
        case .optionSpace: return "⌥Space"
        case .controlOptionSpace: return "⌃⌥Space"
        case .commandShiftSpace: return "⌘⇧Space"
        case .custom: return "Custom"
        }
    }
}

public struct GeminiModelChoice: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let note: String
}

public enum TTSProviderChoice: String, CaseIterable, Sendable {
    case auto          // Gemini Neural TTS when online, System/Local fallback offline
    case geminiNeural  // Gemini 3.8 Flash-Lite Neural TTS
    case localNeural   // Local ONNX neural TTS (when installed) -> System fallback
    case system        // OS native AVSpeechSynthesizer

    public var displayName: String {
        switch self {
        case .auto: "Auto (Gemini Neural Online, System Offline)"
        case .geminiNeural: "Gemini Neural TTS"
        case .localNeural: "Local Neural TTS (ONNX)"
        case .system: "macOS System Voice"
        }
    }
}

public enum ExecutionSafetyMode: String, CaseIterable, Sendable {
    /// Tier 0 & Tier 1 & Tier 2 run directly with Esc kill-switch; Tier 3 always hard-gated.
    case direct
    /// Default. Asks once per request before typing or clicking; Tier 3 hard-gated.
    case confirmMultiStep
    /// Ask before any screen mutation.
    case strict

    public var displayName: String {
        switch self {
        case .direct: "Direct (Execute Immediately, Gate Sensitive Only)"
        case .confirmMultiStep: "Balanced (Ask Once Before Typing or Clicking)"
        case .strict: "Strict (Confirm Before Any Screen Action)"
        }
    }
}

public enum TemperatureUnit: String, CaseIterable, Sendable {
    case celsius
    case fahrenheit

    public var symbol: String { self == .celsius ? "°C" : "°F" }
}

public enum PipThemeChoice: String, CaseIterable, Sendable {
    case system
    case light
    case dark
    case pipGold
    case custom

    public var displayName: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        case .pipGold: "Pip Gold"
        case .custom: "Custom"
        }
    }
}

public enum OutputPanelAnchor: String, CaseIterable, Sendable {
    case topCenter
    case topRight
    case bottomRight
    case bottomLeft
    case cursorFollow

    public var displayName: String {
        switch self {
        case .topCenter: "Top Center (Stationary)"
        case .topRight: "Top Right (Stationary)"
        case .bottomRight: "Bottom Right (Stationary)"
        case .bottomLeft: "Bottom Left (Stationary)"
        case .cursorFollow: "Follow Cursor (Legacy)"
        }
    }

    public var isStationary: Bool { self != .cursorFollow }
}

/// User settings, stored in UserDefaults.
/// `@unchecked Sendable`: `UserDefaults` is documented thread-safe by Foundation for all read/write methods.
public final class PipSettings: @unchecked Sendable {
    private let defaults: UserDefaults

    private enum Key {
        static let debugMode = "debugMode"
        static let preferredLanguages = "preferredLanguages"
        static let hotkey = "hotkey"
        static let customHotkeyKeyCode = "customHotkeyKeyCode"
        static let customHotkeyModifiers = "customHotkeyModifiers"
        static let allowInternet = "allowInternet"
        static let geminiModel = "geminiModel"
        static let wakeWordEnabled = "wakeWordEnabled"
        static let wakeWordPhrases = "wakeWordPhrases"
        static let wakeWordSensitivity = "wakeWordSensitivity"
        static let inputDeviceUID = "inputDeviceUID"
        static let ttsProvider = "ttsProvider"
        static let ttsVoiceName = "ttsVoiceName"
        static let ttsRate = "ttsRate"
        static let ttsSpeed = "ttsSpeed"
        static let ttsVolume = "ttsVolume"
        static let ttsDuckingEnabled = "ttsDuckingEnabled"
        static let wakeChimeEnabled = "wakeChimeEnabled"
        static let pronunciationOverrides = "pronunciationOverrides"
        static let bargeInEnabled = "bargeInEnabled"
        static let executionMode = "executionMode"
        static let weatherEnabled = "weatherEnabled"
        static let ipGeolocationFallback = "ipGeolocationFallback"
        static let googleSearchGrounding = "googleSearchGrounding"
        static let temperatureUnit = "temperatureUnit"
        static let manualLocationCity = "manualLocationCity"
        static let autoStartOnLogin = "autoStartOnLogin"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
        static let theme = "theme"
        static let customAccentHex = "customAccentHex"
        static let panelAnchor = "panelAnchor"
        static let panelPinned = "panelPinned"
        static let panelPinnedOriginX = "panelPinnedOriginX"
        static let panelPinnedOriginY = "panelPinnedOriginY"
        static let panelAutoHideSeconds = "panelAutoHideSeconds"
        static let panelFontSize = "panelFontSize"
        static let panelOpacity = "panelOpacity"
        static let companionServerEnabled = "companionServerEnabled"
        static let companionPort = "companionPort"
    }

    /// Models offered in Control Center. Anything else can still be typed there.
    public static let geminiModelChoices: [GeminiModelChoice] = [
        GeminiModelChoice(id: "gemini-3.5-flash-lite", name: "Gemini 3.5 Flash-Lite", note: "Fastest · free tier"),
        GeminiModelChoice(id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen", note: "Smarter, slower · free tier"),
        GeminiModelChoice(id: "gemini-3-flash-preview", name: "Gemini 3 Flash (preview)", note: "Extra fallback · free access not confirmed"),
    ]
    public static let defaultLanguages = ["en", "id", "ja"]
    public static let defaultGeminiModel = "gemini-3.5-flash-lite"
    /// Used when the main model's free quota runs out.
    public static let backupGeminiModel = "gemini-4-hydrogen"
    /// Tried in this order when the chosen model's free quota is used up. Each model has its own daily
    /// quota, so a later one may still have room. A model without free access fails and is skipped.
    public static let geminiFallbackModels = ["gemini-4-hydrogen", "gemini-3-flash-preview"]
    public static let defaultGeminiTTSModel = "gemini-3.8-flash-lite-tts"
    public static let defaultWakePhrases = ["pip", "hello pip"]
    public static let defaultGeminiVoice = "Kore"
    public static let availableGeminiVoices = [
        "Kore", "Puck", "Charon", "Fenrir", "Aoede", "Leda", "Zephyr", "Orus", "Sulafat", "Vindemiatrix",
    ]
    public static let neuralVoiceCatalog: [NeuralVoiceOption] = [
        NeuralVoiceOption(name: "Kore", tone: "Firm & Clear"),
        NeuralVoiceOption(name: "Puck", tone: "Upbeat & Lively"),
        NeuralVoiceOption(name: "Zephyr", tone: "Bright & Crisp"),
        NeuralVoiceOption(name: "Aoede", tone: "Warm & Conversational"),
        NeuralVoiceOption(name: "Charon", tone: "Calm & Informative"),
        NeuralVoiceOption(name: "Fenrir", tone: "Energetic & Expressive"),
        NeuralVoiceOption(name: "Leda", tone: "Youthful & Friendly"),
        NeuralVoiceOption(name: "Orus", tone: "Steady & Direct"),
        NeuralVoiceOption(name: "Sulafat", tone: "Smooth & Relaxed"),
        NeuralVoiceOption(name: "Vindemiatrix", tone: "Gentle & Articulated"),
    ]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// When on, transcripts and replies are logged, and clips and screenshots are saved to `AppPaths.debugDir`.
    public var debugMode: Bool {
        get { defaults.bool(forKey: Key.debugMode) }
        set { defaults.set(newValue, forKey: Key.debugMode) }
    }

    /// Whisper language codes the user speaks, used to settle close language guesses.
    public var preferredLanguages: [String] {
        get { defaults.stringArray(forKey: Key.preferredLanguages) ?? Self.defaultLanguages }
        set { defaults.set(newValue, forKey: Key.preferredLanguages) }
    }

    public var hotkey: HotkeyChoice {
        get { defaults.string(forKey: Key.hotkey).flatMap(HotkeyChoice.init(rawValue:)) ?? .controlOptionSpace }
        set { defaults.set(newValue.rawValue, forKey: Key.hotkey) }
    }

    public var customHotkeyKeyCode: UInt32 {
        get { UInt32(defaults.integer(forKey: Key.customHotkeyKeyCode)) }
        set { defaults.set(Int(newValue), forKey: Key.customHotkeyKeyCode) }
    }

    public var customHotkeyModifiers: UInt32 {
        get { UInt32(defaults.integer(forKey: Key.customHotkeyModifiers)) }
        set { defaults.set(Int(newValue), forKey: Key.customHotkeyModifiers) }
    }

    /// Whether Pip may use the internet. Off by default; never stored with the key.
    public var allowInternet: Bool {
        get { defaults.bool(forKey: Key.allowInternet) }
        set { defaults.set(newValue, forKey: Key.allowInternet) }
    }

    /// Forgets the settings of the retired offline model (its name and the routing mode). Safe to repeat.
    public func removeRetiredLocalModelKeys() {
        defaults.removeObject(forKey: "model")
        defaults.removeObject(forKey: "brainMode")
    }

    /// Moves a saved Hydrogen choice to the faster Flash-Lite default, once (the user chose Flash-Lite as
    /// main on 2026-12-17: first word 0.6 to 1.4 s against 2.2 to 4.2 s). Choosing Hydrogen again is respected.
    public func migrateGeminiModelToFlashLite() {
        let done = "geminiFlashLiteMigrated"
        guard !defaults.bool(forKey: done) else { return }
        defaults.set(true, forKey: done)
        if geminiModel == Self.backupGeminiModel { geminiModel = Self.defaultGeminiModel }
    }

    /// The Gemini model id.
    public var geminiModel: String {
        get { defaults.string(forKey: Key.geminiModel) ?? Self.defaultGeminiModel }
        set { defaults.set(newValue, forKey: Key.geminiModel) }
    }

    public var wakeWordEnabled: Bool {
        get { defaults.bool(forKey: Key.wakeWordEnabled) }
        set { defaults.set(newValue, forKey: Key.wakeWordEnabled) }
    }

    public var wakeWordPhrases: [String] {
        get { defaults.stringArray(forKey: Key.wakeWordPhrases) ?? Self.defaultWakePhrases }
        set { defaults.set(newValue, forKey: Key.wakeWordPhrases) }
    }

    public var wakeWordSensitivity: Double {
        get {
            let v = defaults.double(forKey: Key.wakeWordSensitivity)
            return v > 0 ? min(max(v, 0.1), 0.95) : 0.55
        }
        set { defaults.set(min(max(newValue, 0.1), 0.95), forKey: Key.wakeWordSensitivity) }
    }

    /// CoreAudio input device UID; nil uses the system default microphone.
    public var inputDeviceUID: String? {
        get { defaults.string(forKey: Key.inputDeviceUID) }
        set {
            if let newValue, !newValue.isEmpty { defaults.set(newValue, forKey: Key.inputDeviceUID) }
            else { defaults.removeObject(forKey: Key.inputDeviceUID) }
        }
    }

    public var ttsProvider: TTSProviderChoice {
        get { defaults.string(forKey: Key.ttsProvider).flatMap(TTSProviderChoice.init(rawValue:)) ?? .auto }
        set { defaults.set(newValue.rawValue, forKey: Key.ttsProvider) }
    }

    public var ttsVoiceName: String {
        get { defaults.string(forKey: Key.ttsVoiceName) ?? Self.defaultGeminiVoice }
        set { defaults.set(newValue, forKey: Key.ttsVoiceName) }
    }

    public var ttsRate: Float {
        get {
            let v = defaults.float(forKey: Key.ttsRate)
            return v > 0 ? min(max(v, 0.3), 0.75) : SpeechStyle.rate
        }
        set { defaults.set(min(max(newValue, 0.3), 0.75), forKey: Key.ttsRate) }
    }

    /// Unified speaking speed multiplier (`0.75x` – `1.50x`, default `1.0x`) applied to both Neural and System TTS.
    public var ttsSpeed: Float {
        get {
            let v = defaults.float(forKey: Key.ttsSpeed)
            return v > 0 ? min(max(v, TTSConfig.minSpeed), TTSConfig.maxSpeed) : TTSConfig.defaultSpeed
        }
        set { defaults.set(min(max(newValue, TTSConfig.minSpeed), TTSConfig.maxSpeed), forKey: Key.ttsSpeed) }
    }

    /// Unified TTS output volume (`0.0` – `1.0`, default `0.95`) applied to both Neural and System TTS.
    public var ttsVolume: Float {
        get {
            guard defaults.object(forKey: Key.ttsVolume) != nil else { return TTSConfig.defaultVolume }
            return min(max(defaults.float(forKey: Key.ttsVolume), 0.0), 1.0)
        }
        set { defaults.set(min(max(newValue, 0.0), 1.0), forKey: Key.ttsVolume) }
    }

    /// Smoothly ducks TTS volume to 20% when the user begins speaking over Pip before confirming barge-in.
    public var ttsDuckingEnabled: Bool {
        get { defaults.object(forKey: Key.ttsDuckingEnabled) == nil ? true : defaults.bool(forKey: Key.ttsDuckingEnabled) }
        set { defaults.set(newValue, forKey: Key.ttsDuckingEnabled) }
    }

    /// Plays a soft zero-I/O synthesized chime when the wake word ("Pip" / "Hello Pip") activates.
    public var wakeChimeEnabled: Bool {
        get { defaults.object(forKey: Key.wakeChimeEnabled) == nil ? true : defaults.bool(forKey: Key.wakeChimeEnabled) }
        set { defaults.set(newValue, forKey: Key.wakeChimeEnabled) }
    }

    /// Optional custom pronunciation dictionary (e.g. `["Canva": "Can-vah", "Pip": "Pip"]`).
    public var pronunciationOverrides: [String: String] {
        get { (defaults.dictionary(forKey: Key.pronunciationOverrides) as? [String: String]) ?? [:] }
        set { defaults.set(newValue, forKey: Key.pronunciationOverrides) }
    }

    /// Snapshot of all TTS configuration hooks for `TTSRouter` / `GeminiNeuralTTSEngine` / `SystemTTSEngine`.
    public var ttsConfig: TTSConfig {
        TTSConfig(
            provider: ttsProvider,
            voiceName: ttsVoiceName,
            speakingSpeed: ttsSpeed,
            volume: ttsVolume,
            duckingEnabled: ttsDuckingEnabled,
            pronunciationOverrides: pronunciationOverrides
        )
    }

    public var bargeInEnabled: Bool {
        get { defaults.object(forKey: Key.bargeInEnabled) == nil ? true : defaults.bool(forKey: Key.bargeInEnabled) }
        set { defaults.set(newValue, forKey: Key.bargeInEnabled) }
    }

    public var executionMode: ExecutionSafetyMode {
        get { defaults.string(forKey: Key.executionMode).flatMap(ExecutionSafetyMode.init(rawValue:)) ?? .confirmMultiStep }
        set { defaults.set(newValue.rawValue, forKey: Key.executionMode) }
    }

    /// "Direct" used to be the default and was saved without anyone choosing it. Replace it once;
    /// picking it again in the Control Center afterwards is respected.
    public func migrateExecutionModeToAsk() {
        let done = "executionModeAskMigrated"
        guard !defaults.bool(forKey: done) else { return }
        defaults.set(true, forKey: done)
        if executionMode == .direct { executionMode = .confirmMultiStep }
    }

    public var weatherEnabled: Bool {
        get { defaults.object(forKey: Key.weatherEnabled) == nil ? true : defaults.bool(forKey: Key.weatherEnabled) }
        set { defaults.set(newValue, forKey: Key.weatherEnabled) }
    }

    public var ipGeolocationFallback: Bool {
        get { defaults.object(forKey: Key.ipGeolocationFallback) == nil ? true : defaults.bool(forKey: Key.ipGeolocationFallback) }
        set { defaults.set(newValue, forKey: Key.ipGeolocationFallback) }
    }

    public var googleSearchGrounding: Bool {
        get { defaults.object(forKey: Key.googleSearchGrounding) == nil ? true : defaults.bool(forKey: Key.googleSearchGrounding) }
        set { defaults.set(newValue, forKey: Key.googleSearchGrounding) }
    }

    public var temperatureUnit: TemperatureUnit {
        get { defaults.string(forKey: Key.temperatureUnit).flatMap(TemperatureUnit.init(rawValue:)) ?? .celsius }
        set { defaults.set(newValue.rawValue, forKey: Key.temperatureUnit) }
    }

    public var manualLocationCity: String {
        get { defaults.string(forKey: Key.manualLocationCity) ?? "" }
        set { defaults.set(newValue, forKey: Key.manualLocationCity) }
    }

    /// Whether Pip registers as a macOS Login Item (`SMAppService.mainApp`) to auto-start on login.
    public var autoStartOnLogin: Bool {
        get { defaults.bool(forKey: Key.autoStartOnLogin) }
        set { defaults.set(newValue, forKey: Key.autoStartOnLogin) }
    }

    /// Whether the user has completed the first-run Onboarding Wizard.
    public var hasCompletedOnboarding: Bool {
        get { defaults.bool(forKey: Key.hasCompletedOnboarding) }
        set { defaults.set(newValue, forKey: Key.hasCompletedOnboarding) }
    }

    public var theme: PipThemeChoice {
        get { defaults.string(forKey: Key.theme).flatMap(PipThemeChoice.init(rawValue:)) ?? .pipGold }
        set { defaults.set(newValue.rawValue, forKey: Key.theme) }
    }

    /// Hex accent color used when `theme == .custom` (e.g. `"#3B82F6"`).
    public var customAccentHex: String {
        get { defaults.string(forKey: Key.customAccentHex) ?? "#3B82F6" }
        set { defaults.set(newValue, forKey: Key.customAccentHex) }
    }

    public var panelAnchor: OutputPanelAnchor {
        get { defaults.string(forKey: Key.panelAnchor).flatMap(OutputPanelAnchor.init(rawValue:)) ?? .topCenter }
        set { defaults.set(newValue.rawValue, forKey: Key.panelAnchor) }
    }

    /// When true, keeps the stationary Output Panel pinned at `panelPinnedOrigin` (or current position)
    /// and prevents auto-hide from dismissing it prematurely.
    public var panelPinned: Bool {
        get { defaults.bool(forKey: Key.panelPinned) }
        set { defaults.set(newValue, forKey: Key.panelPinned) }
    }

    /// Persisted custom screen origin (AppKit coordinates) when the user drags or pins the Output Panel.
    public var panelPinnedOrigin: CGPoint? {
        get {
            guard defaults.object(forKey: Key.panelPinnedOriginX) != nil,
                  defaults.object(forKey: Key.panelPinnedOriginY) != nil else { return nil }
            return CGPoint(
                x: defaults.double(forKey: Key.panelPinnedOriginX),
                y: defaults.double(forKey: Key.panelPinnedOriginY)
            )
        }
        set {
            if let pt = newValue {
                defaults.set(Double(pt.x), forKey: Key.panelPinnedOriginX)
                defaults.set(Double(pt.y), forKey: Key.panelPinnedOriginY)
            } else {
                defaults.removeObject(forKey: Key.panelPinnedOriginX)
                defaults.removeObject(forKey: Key.panelPinnedOriginY)
            }
        }
    }

    public var panelAutoHideSeconds: Double {
        get {
            let v = defaults.double(forKey: Key.panelAutoHideSeconds)
            return defaults.object(forKey: Key.panelAutoHideSeconds) == nil ? 8.0 : max(0, min(v, 60))
        }
        set { defaults.set(max(0, min(newValue, 60)), forKey: Key.panelAutoHideSeconds) }
    }

    public var panelFontSize: Double {
        get {
            let v = defaults.double(forKey: Key.panelFontSize)
            return v >= 11 ? min(v, 22) : 14.0
        }
        set { defaults.set(min(max(newValue, 11), 22), forKey: Key.panelFontSize) }
    }

    public var panelOpacity: Double {
        get {
            let v = defaults.double(forKey: Key.panelOpacity)
            return v >= 0.5 ? min(v, 1.0) : 0.96
        }
        set { defaults.set(min(max(newValue, 0.5), 1.0), forKey: Key.panelOpacity) }
    }

    public var companionServerEnabled: Bool {
        get { defaults.bool(forKey: Key.companionServerEnabled) }
        set { defaults.set(newValue, forKey: Key.companionServerEnabled) }
    }

    public var companionPort: Int {
        get {
            let p = defaults.integer(forKey: Key.companionPort)
            return (1024...65535).contains(p) ? p : 47821
        }
        set { defaults.set(min(max(newValue, 1024), 65535), forKey: Key.companionPort) }
    }

    /// Capabilities currently permitted by user preferences when Allow Internet is ON.
    public var enabledNetworkCapabilities: Set<NetworkCapability> {
        guard allowInternet else { return [] }
        var caps: Set<NetworkCapability> = [.gemini]
        if weatherEnabled { caps.insert(.weather) }
        if ipGeolocationFallback { caps.insert(.ipGeolocation) }
        return caps
    }
}
