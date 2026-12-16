import AppKit
import PipCore
import PipPlatformMac
import SwiftUI

public enum OnboardingStep: Int, CaseIterable, Sendable {
    case welcome = 0
    case permissions = 1
    case micCalibration = 2
    case apiKey = 3
    case ready = 4

    public var title: String {
        switch self {
        case .welcome: "Welcome to Pip"
        case .permissions: "System Permissions"
        case .micCalibration: "Mic & Wake-Word"
        case .apiKey: "Secure API Key"
        case .ready: "You're All Set"
        }
    }
}

@MainActor
public final class OnboardingViewModel: ObservableObject {
    public let settings: PipSettings
    public let secretStore: any SecretStoring

    @Published public var step: OnboardingStep = .welcome
    @Published public var permissions: PermissionSnapshot = Permissions.snapshot()
    @Published public var inputDevices: [AudioInputDevice] = []
    @Published public var selectedInputUID: String
    @Published public var wakeWordEnabled: Bool
    @Published public var wakeSensitivity: Double
    @Published public var micLevel: Float = 0
    @Published public var apiKeyInput: String = ""
    @Published public var hasStoredKey: Bool
    @Published public var keyStatusMessage: String = ""

    public var levelProvider: () -> Float = { 0 }
    public var onSettingsChanged: (() -> Void)?
    public var onWakeWordToggled: ((Bool) -> Void)?
    public var onInputDeviceChanged: ((String?) -> Void)?
    public var onCompleted: (() -> Void)?

    private var timer: Timer?

    public init(settings: PipSettings, secretStore: any SecretStoring) {
        self.settings = settings
        self.secretStore = secretStore
        self.selectedInputUID = settings.inputDeviceUID ?? ""
        self.wakeWordEnabled = settings.wakeWordEnabled
        self.wakeSensitivity = settings.wakeWordSensitivity
        self.hasStoredKey = secretStore.hasKey
    }

    public func startMonitoring() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.micLevel = self.levelProvider()
            }
        }
    }

    public func stopMonitoring() {
        timer?.invalidate()
        timer = nil
    }

    public func refresh() {
        permissions = Permissions.snapshot()
        inputDevices = AudioInputDevice.availableDevices()
        hasStoredKey = secretStore.hasKey
    }

    public func saveKey() {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try secretStore.save(trimmed)
            apiKeyInput = ""
            hasStoredKey = true
            settings.allowInternet = true
            keyStatusMessage = "Saved securely in macOS Keychain."
            onSettingsChanged?()
        } catch {
            keyStatusMessage = "Could not save to Keychain."
        }
    }

    public func finishOnboarding() {
        settings.inputDeviceUID = selectedInputUID.isEmpty ? nil : selectedInputUID
        settings.wakeWordEnabled = wakeWordEnabled
        settings.wakeWordSensitivity = wakeSensitivity
        settings.hasCompletedOnboarding = true
        onSettingsChanged?()
        onCompleted?()
    }
}

public struct OnboardingView: View {
    @ObservedObject var vm: OnboardingViewModel
    let onClose: () -> Void

    public init(vm: OnboardingViewModel, onClose: @escaping () -> Void) {
        self.vm = vm
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Header + Step Indicator
            HStack(spacing: 12) {
                Image(systemName: "crown.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(Color(red: 0.98, green: 0.79, blue: 0.20))
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.step.title).font(.title3.bold())
                    Text("Step \(vm.step.rawValue + 1) of \(OnboardingStep.allCases.count)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 6) {
                    ForEach(OnboardingStep.allCases, id: \.self) { s in
                        Circle()
                            .fill(s.rawValue <= vm.step.rawValue ? Color.orange : Color.secondary.opacity(0.25))
                            .frame(width: 8, height: 8)
                    }
                }
            }
            .padding(20)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch vm.step {
                    case .welcome: welcomeStep
                    case .permissions: permissionsStep
                    case .micCalibration: micCalibrationStep
                    case .apiKey: apiKeyStep
                    case .ready: readyStep
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            HStack {
                if vm.step.rawValue > 0 {
                    Button("Back") {
                        if let prev = OnboardingStep(rawValue: vm.step.rawValue - 1) { vm.step = prev }
                    }
                }
                Spacer()
                if vm.step == .ready {
                    Button("Start Using Pip") {
                        vm.finishOnboarding()
                        onClose()
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button(vm.step == .apiKey && !vm.hasStoredKey ? "Skip (Offline Mode)" : "Continue") {
                        if let next = OnboardingStep(rawValue: vm.step.rawValue + 1) { vm.step = next }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(16)
        }
        .frame(width: 620, height: 460)
        .onAppear { vm.startMonitoring() }
        .onDisappear { vm.stopMonitoring() }
    }

    private var welcomeStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Meet Pip — your hands-free desktop AI assistant.")
                .font(.headline)
            Text("Pip runs local speech recognition (Whisper + Silero VAD) on your Mac, keeps API keys strictly inside the macOS Keychain, and blocks external network traffic whenever Allow Internet is off.")
                .foregroundStyle(.secondary)
            Label("Voice-first: say \"Pip\" or \"Hello Pip\", or hold ⌃⌥Space.", systemImage: "waveform")
            Label("Universal control: works across browsers, editors, and native apps.", systemImage: "cursorarrow.click.2")
            Label("Safe by default: destructive actions always ask for confirmation.", systemImage: "checkmark.shield")
        }
    }

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Grant macOS permissions so Pip can hear you and control apps.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button("Re-check") { vm.refresh() }
            }
            permRow("Microphone", granted: vm.permissions.microphone == .granted) {
                let model = vm
                Permissions.requestMicrophone { _ in Task { @MainActor in model.refresh() } }
            } settingsURL: { Permissions.microphoneSettingsURL }

            permRow("Accessibility", granted: vm.permissions.accessibility == .granted) {
                Permissions.requestAccessibility(); vm.refresh()
            } settingsURL: { Permissions.accessibilitySettingsURL }

            permRow("Screen Recording", granted: vm.permissions.screenRecording == .granted) {
                Permissions.requestScreenRecording(); vm.refresh()
            } settingsURL: { Permissions.screenRecordingSettingsURL }
        }
    }

    private func permRow(_ title: String, granted: Bool, request: @escaping () -> Void, settingsURL: () -> URL?) -> some View {
        HStack {
            Circle().fill(granted ? Color.green : Color.orange).frame(width: 10, height: 10)
            Text(title).font(.headline)
            Spacer()
            Text(granted ? "Granted" : "Needed")
                .font(.caption.bold())
                .foregroundStyle(granted ? .green : .orange)
            if !granted {
                Button("Grant", action: request)
                if let url = settingsURL() {
                    Button("Settings") { NSWorkspace.shared.open(url) }
                }
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    private var micCalibrationStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Microphone", selection: $vm.selectedInputUID) {
                Text("System Default Microphone").tag("")
                ForEach(vm.inputDevices) { dev in Text(dev.name).tag(dev.id) }
            }
            .onChange(of: vm.selectedInputUID) { _, uid in
                vm.onInputDeviceChanged?(uid.isEmpty ? nil : uid)
            }

            Toggle("Enable Hands-Free Wake Word (\"Pip\" / \"Hello Pip\")", isOn: $vm.wakeWordEnabled)
                .onChange(of: vm.wakeWordEnabled) { _, on in vm.onWakeWordToggled?(on) }

            HStack {
                Text("Sensitivity: \(Int(vm.wakeSensitivity * 100))%")
                Slider(value: $vm.wakeSensitivity, in: 0.15...0.9)
            }

            HStack {
                Text("Live Mic Level:")
                ProgressView(value: Double(min(1, vm.micLevel * 12)))
                    .tint(.orange)
            }
            Text("Speak normally to verify the meter moves smoothly above the background noise floor.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var apiKeyStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Optional: Add your Gemini API key for online reasoning, Google Search grounding, and Neural TTS.")
                .foregroundStyle(.secondary)
            Text("Stored exclusively in your macOS Keychain — never in plain text.")
                .font(.caption).foregroundStyle(.secondary)

            HStack {
                SecureField(vm.hasStoredKey ? "Key already saved in Keychain" : "Paste Gemini API key (AIza…)", text: $vm.apiKeyInput)
                    .textFieldStyle(.roundedBorder)
                Button("Save to Keychain") { vm.saveKey() }
                    .disabled(vm.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if !vm.keyStatusMessage.isEmpty {
                Text(vm.keyStatusMessage).font(.caption).foregroundStyle(.green)
            }
        }
    }

    private var readyStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Pip is ready!")
                .font(.headline)
            Text("Say \"Pip\" or \"Hello Pip\", or hold ⌃⌥Space to speak. You can open Control Center anytime from the menu bar or by saying \"Open Pip settings\".")
                .foregroundStyle(.secondary)
        }
    }
}

/// Hosts the standalone first-run Onboarding Wizard window.
@MainActor
public final class OnboardingWindowController: NSObject, NSWindowDelegate {
    private let viewModel: OnboardingViewModel
    private var window: NSWindow?

    public init(viewModel: OnboardingViewModel) {
        self.viewModel = viewModel
        super.init()
    }

    public func show() {
        if window == nil {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 620, height: 460),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            win.title = "Pip Setup Wizard"
            win.isReleasedWhenClosed = false
            win.delegate = self
            win.contentView = NSHostingView(rootView: OnboardingView(vm: viewModel) { [weak win] in
                win?.close()
            })
            win.center()
            self.window = win
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    public func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}
