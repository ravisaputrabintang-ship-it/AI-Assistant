import AppKit
import PipCore
import PipPlatformMac
import PipServices
import SwiftUI

public enum ControlCenterSection: String, CaseIterable, Identifiable, Sendable {
    case overview = "Overview"
    case permissions = "Permissions"
    case voiceAudio = "Voice & Audio"
    case intelligence = "Intelligence & Tools"
    case appearance = "Appearance & HUD"
    case diagnostics = "Diagnostics & Companion"

    public var id: String { rawValue }
    public var icon: String {
        switch self {
        case .overview: "sparkles"
        case .permissions: "checkmark.shield"
        case .voiceAudio: "waveform"
        case .intelligence: "brain"
        case .appearance: "paintbrush"
        case .diagnostics: "wrench.and.screwdriver"
        }
    }
}

/// Observable state bridge connecting the standalone Control Center desktop UI to `PipSettings`,
/// `Permissions`, `AudioInputDevice`, `GeminiKeyStore`, `LocationService`, and `PipCoordinator`.
@MainActor
public final class ControlCenterViewModel: ObservableObject {
    public let settings: PipSettings
    public let keyStore: GeminiKeyStore

    @Published public var selectedSection: ControlCenterSection = .overview
    @Published public var permissions: PermissionSnapshot = Permissions.snapshot()
    @Published public var inputDevices: [AudioInputDevice] = []
    @Published public var micLevel: Float = 0
    @Published public var brainStatusText: String = "Checking…"
    @Published public var locationText: String = "Not resolved yet"
    @Published public var companionQRURI: String = ""
    @Published public var recentLogs: [String] = []
    @Published public var quickPromptText: String = ""
    @Published public var apiKeyInput: String = ""
    @Published public var hasStoredKey: Bool = false
    @Published public var apiKeyStatus: String = ""
    @Published public var usageToday: [UsageRow] = []
    @Published public var usageAll: [UsageRow] = []
    private var liveTicks = 0

    // Mirrored persisted settings (triggering immediate SwiftUI updates + coordinator callbacks)
    @Published public var allowInternet: Bool
    @Published public var geminiModel: String
    @Published public var wakeWordEnabled: Bool
    @Published public var wakePhrasesText: String
    @Published public var wakeSensitivity: Double
    @Published public var hotkey: HotkeyChoice
    @Published public var selectedInputUID: String
    @Published public var ttsProvider: TTSProviderChoice
    @Published public var ttsVoiceName: String
    @Published public var ttsRate: Double
    @Published public var ttsSpeed: Double
    @Published public var ttsVolume: Double
    @Published public var ttsDuckingEnabled: Bool
    @Published public var wakeChimeEnabled: Bool
    @Published public var pronunciationOverridesText: String
    @Published public var bargeInEnabled: Bool
    @Published public var executionMode: ExecutionSafetyMode
    @Published public var weatherEnabled: Bool
    @Published public var ipGeoFallback: Bool
    @Published public var googleSearchGrounding: Bool
    @Published public var temperatureUnit: TemperatureUnit
    @Published public var manualLocationCity: String
    @Published public var autoStartOnLogin: Bool
    @Published public var theme: PipThemeChoice
    @Published public var customAccentHex: String
    @Published public var panelAnchor: OutputPanelAnchor
    @Published public var panelFontSize: Double
    @Published public var panelOpacity: Double
    @Published public var panelAutoHide: Double
    @Published public var debugMode: Bool
    @Published public var companionEnabled: Bool
    @Published public var companionPort: Int

    public var onSettingsChanged: (() -> Void)?
    public var onWakeWordToggled: ((Bool) -> Void)?
    public var onHotkeyChanged: ((HotkeyChoice) -> Void)?
    public var onInputDeviceChanged: ((String?) -> Void)?
    public var onPreviewVoice: ((String) -> Void)?
    public var onSubmitPrompt: ((String) -> Void)?
    public var onCompanionToggled: ((Bool, Int) -> Void)?
    public var onRequestLocationPermission: (() -> Void)?
    public var onRefreshLiveInfo: (() async -> (brain: String, location: String, companionURI: String))?
    public var levelProvider: () -> Float = { 0 }

    private var refreshTimer: Timer?
    private var pendingTextCommit: Task<Void, Never>?

    public init(settings: PipSettings, keyStore: GeminiKeyStore) {
        self.settings = settings
        self.keyStore = keyStore
        self.hasStoredKey = keyStore.hasKey
        self.allowInternet = settings.allowInternet
        self.geminiModel = settings.geminiModel
        self.wakeWordEnabled = settings.wakeWordEnabled
        self.wakePhrasesText = settings.wakeWordPhrases.joined(separator: ", ")
        self.wakeSensitivity = settings.wakeWordSensitivity
        self.hotkey = settings.hotkey
        self.selectedInputUID = settings.inputDeviceUID ?? ""
        self.ttsProvider = settings.ttsProvider
        self.ttsVoiceName = settings.ttsVoiceName
        self.ttsRate = Double(settings.ttsRate)
        self.ttsSpeed = Double(settings.ttsSpeed)
        self.ttsVolume = Double(settings.ttsVolume)
        self.ttsDuckingEnabled = settings.ttsDuckingEnabled
        self.wakeChimeEnabled = settings.wakeChimeEnabled
        self.pronunciationOverridesText = settings.pronunciationOverrides
            .sorted(by: { $0.key < $1.key })
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ", ")
        self.bargeInEnabled = settings.bargeInEnabled
        self.executionMode = settings.executionMode
        self.weatherEnabled = settings.weatherEnabled
        self.ipGeoFallback = settings.ipGeolocationFallback
        self.googleSearchGrounding = settings.googleSearchGrounding
        self.temperatureUnit = settings.temperatureUnit
        self.manualLocationCity = settings.manualLocationCity
        self.autoStartOnLogin = settings.autoStartOnLogin
        self.theme = settings.theme
        self.customAccentHex = settings.customAccentHex
        self.panelAnchor = settings.panelAnchor
        self.panelFontSize = settings.panelFontSize
        self.panelOpacity = settings.panelOpacity
        self.panelAutoHide = settings.panelAutoHideSeconds
        self.debugMode = settings.debugMode
        self.companionEnabled = settings.companionServerEnabled
        self.companionPort = settings.companionPort
    }

    public func startLiveRefresh() {
        refreshAll()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let level = self.levelProvider()
                // Publishing redraws the whole window, so ignore changes too small to see.
                if abs(level - self.micLevel) > 0.002 { self.micLevel = level }
                self.liveTicks += 1
                if self.liveTicks % 20 == 0 { self.refreshUsage() }
            }
        }
    }

    public func refreshUsage() {
        let ledger = UsageStore.shared.snapshot()
        let today = ledger.rows(day: UsageLedger.dayKey(Date()))
        let all = ledger.rowsAllKept()
        if today != usageToday { usageToday = today }
        if all != usageAll { usageAll = all }
    }

    public func stopLiveRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    public func refreshAll() {
        permissions = Permissions.snapshot()
        inputDevices = AudioInputDevice.availableDevices()
        hasStoredKey = keyStore.hasKey
        refreshUsage()
        recentLogs = PipLog.recentLines()
        // Sync settings that may have been changed from Menu Bar or Onboarding Wizard
        if wakeWordEnabled != settings.wakeWordEnabled { wakeWordEnabled = settings.wakeWordEnabled }
        if allowInternet != settings.allowInternet { allowInternet = settings.allowInternet }
        if debugMode != settings.debugMode { debugMode = settings.debugMode }
        Task { @MainActor [weak self] in
            guard let self, let info = await self.onRefreshLiveInfo?() else { return }
            self.brainStatusText = info.brain
            self.locationText = info.location
            self.companionQRURI = info.companionURI
        }
    }

    /// Saves typed text shortly after the last keystroke, so Return is not needed.
    public func commitTextSoon() {
        pendingTextCommit?.cancel()
        pendingTextCommit = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            self?.persistAndNotify()
        }
    }

    /// Saves a still-waiting text edit now (the window is closing).
    public func commitPendingText() {
        if pendingTextCommit != nil { persistAndNotify() }
    }

    public func persistAndNotify() {
        pendingTextCommit?.cancel()
        pendingTextCommit = nil
        settings.allowInternet = allowInternet
        settings.geminiModel = geminiModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? PipSettings.defaultGeminiModel : geminiModel.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.wakeWordEnabled = wakeWordEnabled
        let parsedPhrases = wakePhrasesText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        settings.wakeWordPhrases = parsedPhrases.isEmpty ? PipSettings.defaultWakePhrases : parsedPhrases
        settings.wakeWordSensitivity = wakeSensitivity
        settings.hotkey = hotkey
        settings.inputDeviceUID = selectedInputUID.isEmpty ? nil : selectedInputUID
        settings.ttsProvider = ttsProvider
        settings.ttsVoiceName = ttsVoiceName
        settings.ttsRate = Float(ttsRate)
        settings.ttsSpeed = Float(ttsSpeed)
        settings.ttsVolume = Float(ttsVolume)
        settings.ttsDuckingEnabled = ttsDuckingEnabled
        settings.wakeChimeEnabled = wakeChimeEnabled
        var parsedOverrides: [String: String] = [:]
        for entry in pronunciationOverridesText.split(whereSeparator: { $0 == "," || $0 == "\n" }) {
            let parts = entry.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                let k = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let v = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !k.isEmpty && !v.isEmpty { parsedOverrides[k] = v }
            }
        }
        settings.pronunciationOverrides = parsedOverrides
        settings.bargeInEnabled = bargeInEnabled
        settings.executionMode = executionMode
        settings.weatherEnabled = weatherEnabled
        settings.ipGeolocationFallback = ipGeoFallback
        settings.googleSearchGrounding = googleSearchGrounding
        settings.temperatureUnit = temperatureUnit
        settings.manualLocationCity = manualLocationCity
        settings.autoStartOnLogin = autoStartOnLogin
        settings.theme = theme
        settings.customAccentHex = customAccentHex
        settings.panelAnchor = panelAnchor
        settings.panelFontSize = panelFontSize
        settings.panelOpacity = panelOpacity
        settings.panelAutoHideSeconds = panelAutoHide
        settings.debugMode = debugMode
        settings.companionServerEnabled = companionEnabled
        settings.companionPort = companionPort
        onSettingsChanged?()
    }

    public func saveAPIKey() {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try keyStore.save(trimmed)
            apiKeyInput = ""
            hasStoredKey = true
            apiKeyStatus = "Saved securely in macOS Keychain."
            if !allowInternet { allowInternet = true }
            persistAndNotify()
        } catch {
            apiKeyStatus = "Keychain save failed."
        }
    }

    public func removeAPIKey() {
        do {
            try keyStore.remove()
            hasStoredKey = false
            apiKeyStatus = "Removed key from Keychain."
            if allowInternet { allowInternet = false }
            persistAndNotify()
        } catch {
            apiKeyStatus = "Keychain removal failed."
        }
    }

    public var permittedHosts: [String] {
        NetworkPolicy.permittedExternalHosts(internetAllowed: allowInternet,
                                             enabledCapabilities: settings.enabledNetworkCapabilities)
    }
}
