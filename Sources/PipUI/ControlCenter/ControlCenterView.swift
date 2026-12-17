import AppKit
import PipCore
import PipPlatformMac
import PipServices
import SwiftUI

public struct ControlCenterView: View {
    @ObservedObject var vm: ControlCenterViewModel
    @Environment(\.colorScheme) private var systemScheme

    public init(vm: ControlCenterViewModel) {
        self.vm = vm
    }

    private var palette: PipThemePalette {
        PipThemePalette.palette(for: vm.theme, systemIsDark: systemScheme == .dark, customAccentHex: vm.customAccentHex)
    }

    private var preferredScheme: ColorScheme? {
        switch vm.theme {
        case .light: return .light
        case .dark: return .dark
        case .pipGold: return .light
        case .system, .custom: return nil
        }
    }

    private var accentColor: Color {
        Color(red: palette.accent.r, green: palette.accent.g, blue: palette.accent.b, opacity: palette.accent.a)
    }

    public var body: some View {
        NavigationSplitView {
            List(ControlCenterSection.allCases, selection: $vm.selectedSection) { section in
                Label(section.rawValue, systemImage: section.icon)
                    .tag(section)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch vm.selectedSection {
                    case .overview: overviewPane
                    case .permissions: permissionsPane
                    case .voiceAudio: voiceAudioPane
                    case .intelligence: intelligencePane
                    case .appearance: appearancePane
                    case .diagnostics: diagnosticsPane
                    }
                }
                .padding(24)
                .frame(maxWidth: 740, alignment: .leading)
            }
            .background(vm.theme == .pipGold ? Color(red: 0.98, green: 0.79, blue: 0.20).opacity(0.08) : Color.clear)
        }
        .tint(vm.theme == .pipGold ? Color(red: 0.85, green: 0.62, blue: 0.05) : accentColor)
        .preferredColorScheme(preferredScheme)
        .frame(minWidth: 760, minHeight: 540)
        .onAppear { vm.startLiveRefresh() }
        .onDisappear { vm.stopLiveRefresh() }
    }

    // MARK: 1. Overview

    private var overviewPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "crown.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(Color(red: 0.98, green: 0.79, blue: 0.20))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pip Control Center").font(.title2.bold())
                    Text("Hands-Free Desktop AI Assistant").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh Status") { vm.refreshAll() }
            }

            HStack(spacing: 12) {
                statusCard(title: "Brain", value: vm.brainStatusText, icon: "brain")
                statusCard(title: "Location", value: vm.locationText, icon: "location.fill")
                statusCard(title: "Wake Word", value: vm.wakeWordEnabled ? "Listening (\"Pip\")" : "Push-to-Talk Only", icon: "waveform")
            }

            GroupBox("General & Hands-Free Quick Command") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Start Pip Automatically at Login", isOn: $vm.autoStartOnLogin)
                        .onChange(of: vm.autoStartOnLogin) { _, _ in
                            vm.persistAndNotify()
                        }

                    Toggle("Enable Hands-Free Wake Word (\"Pip\" / \"Hello Pip\")", isOn: $vm.wakeWordEnabled)
                        .onChange(of: vm.wakeWordEnabled) { _, val in
                            vm.persistAndNotify()
                            vm.onWakeWordToggled?(val)
                        }

                    HStack {
                        Text("Live Mic Level").font(.caption).foregroundStyle(.secondary)
                        ProgressView(value: Double(min(1, vm.micLevel * 12)))
                            .tint(.orange)
                    }

                    Divider()
                    HStack {
                        TextField("Ask Pip or run an OS command directly (e.g. \"What's the weather?\", \"Open Safari\")…",
                                  text: $vm.quickPromptText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { sendQuickPrompt() }
                        Button("Run") { sendQuickPrompt() }
                            .buttonStyle(.borderedProminent)
                            .disabled(vm.quickPromptText.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .padding(8)
            }
        }
    }

    private func sendQuickPrompt() {
        let text = vm.quickPromptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        vm.quickPromptText = ""
        vm.onSubmitPrompt?(text)
    }

    private func statusCard(title: String, value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.headline).lineLimit(2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: 2. Permissions Center

    private var permissionsPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("System Permissions").font(.title2.bold())
                Spacer()
                Button("Re-check Permissions") { vm.refreshAll() }
            }
            Text("Grant macOS permissions below so Pip can hear wake words, inspect windows, automate any app, and resolve real-time local weather.")
                .font(.subheadline).foregroundStyle(.secondary)

            permissionRow(
                title: "Microphone",
                detail: "Required for push-to-talk and hands-free wake-word detection.",
                status: vm.permissions.microphone,
                onRequest: {
                    let viewModel = vm
                    Permissions.requestMicrophone { _ in
                        Task { @MainActor in viewModel.refreshAll() }
                    }
                },
                settingsURL: Permissions.microphoneSettingsURL
            )
            permissionRow(
                title: "Screen Recording",
                detail: "Allows Pip to capture displays for visual questions and canvas apps.",
                status: vm.permissions.screenRecording,
                onRequest: { Permissions.requestScreenRecording(); vm.refreshAll() },
                settingsURL: Permissions.screenRecordingSettingsURL
            )
            permissionRow(
                title: "Accessibility",
                detail: "Enables universal semantic UI reading, text injection, and keyboard/mouse automation.",
                status: vm.permissions.accessibility,
                onRequest: { Permissions.requestAccessibility(); vm.refreshAll() },
                settingsURL: Permissions.accessibilitySettingsURL
            )
            permissionRow(
                title: "Input Monitoring",
                detail: "Improves global user-takeover detection while autonomous tasks run.",
                status: vm.permissions.inputMonitoring,
                onRequest: { Permissions.requestInputMonitoring(); vm.refreshAll() },
                settingsURL: Permissions.inputMonitoringSettingsURL
            )
            permissionRow(
                title: "Location Services",
                detail: "Provides real-time local city/timezone for live weather (IP fallback used if off).",
                status: vm.permissions.location,
                onRequest: { vm.onRequestLocationPermission?(); vm.refreshAll() },
                settingsURL: Permissions.locationSettingsURL
            )
            permissionRow(
                title: "Automation (Apple Events)",
                detail: "Optional OS scripting control for volume, Finder, Safari, Notes, and media.",
                status: vm.permissions.automation,
                onRequest: nil,
                settingsURL: Permissions.automationSettingsURL
            )
        }
    }

    private func permissionRow(title: String, detail: String, status: PermissionSnapshot.Status,
                               onRequest: (() -> Void)?, settingsURL: URL?) -> some View {
        HStack(spacing: 12) {
            Circle()
                .fill(statusColor(status))
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.headline)
                    Text(statusLabel(status))
                        .font(.caption.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(statusColor(status).opacity(0.18), in: Capsule())
                        .foregroundStyle(statusColor(status))
                }
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if status != .granted, let onRequest {
                Button("Request", action: onRequest)
            }
            if let settingsURL {
                Button("Open Settings") { NSWorkspace.shared.open(settingsURL) }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private func statusColor(_ s: PermissionSnapshot.Status) -> Color {
        switch s {
        case .granted: .green
        case .notAsked, .optionalNotVerified: .orange
        case .denied: .red
        }
    }

    private func statusLabel(_ s: PermissionSnapshot.Status) -> String {
        switch s {
        case .granted: "Granted"
        case .notAsked: "Not Asked"
        case .denied: "Off"
        case .optionalNotVerified: "On Demand"
        }
    }

    // MARK: 3. Voice & Audio

    private var voiceAudioPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Voice & Audio Controls").font(.title2.bold())

            GroupBox("Input & Wake Word") {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Microphone Device", selection: $vm.selectedInputUID) {
                        Text("System Default Microphone").tag("")
                        ForEach(vm.inputDevices) { dev in
                            Text(dev.name).tag(dev.id)
                        }
                    }
                    .onChange(of: vm.selectedInputUID) { _, uid in
                        vm.persistAndNotify()
                        vm.onInputDeviceChanged?(uid.isEmpty ? nil : uid)
                    }

                    Picker("Push-to-Talk Hotkey", selection: $vm.hotkey) {
                        ForEach([HotkeyChoice.optionSpace, .controlOptionSpace, .commandShiftSpace], id: \.self) { choice in
                            Text(choice.displayName).tag(choice)
                        }
                    }
                    .onChange(of: vm.hotkey) { _, choice in
                        vm.persistAndNotify()
                        vm.onHotkeyChanged?(choice)
                    }

                    Toggle("Hands-Free Wake Word Detection", isOn: $vm.wakeWordEnabled)
                        .onChange(of: vm.wakeWordEnabled) { _, val in
                            vm.persistAndNotify()
                            vm.onWakeWordToggled?(val)
                        }

                    HStack {
                        Text("Wake Phrases (comma-separated):")
                        TextField("pip, hello pip", text: $vm.wakePhrasesText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { vm.persistAndNotify() }
                            .onChange(of: vm.wakePhrasesText) { _, _ in vm.commitTextSoon() }
                    }

                    HStack {
                        Text("Sensitivity: \(Int(vm.wakeSensitivity * 100))%")
                        Slider(value: $vm.wakeSensitivity, in: 0.15...0.9)
                            .onChange(of: vm.wakeSensitivity) { _, _ in vm.persistAndNotify() }
                    }

                    // Live Mic Level vs Sensitivity Trigger Threshold Meter
                    HStack(spacing: 10) {
                        Text("Mic & Threshold:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        GeometryReader { geo in
                            let levelFrac = CGFloat(min(1.0, max(0.0, Double(vm.micLevel) * 12.0)))
                            let threshFrac = CGFloat(min(0.95, max(0.08, (1.0 - vm.wakeSensitivity) * 0.85)))
                            ZStack(alignment: .leading) {
                                Capsule().fill(.secondary.opacity(0.20))
                                Capsule()
                                    .fill(levelFrac >= threshFrac ? Color.green : Color.orange)
                                    .frame(width: geo.size.width * levelFrac)
                                Rectangle()
                                    .fill(Color.primary.opacity(0.8))
                                    .frame(width: 2, height: 12)
                                    .offset(x: geo.size.width * threshFrac)
                            }
                        }
                        .frame(height: 10)
                    }

                    Toggle("Play Soft Wake Chime on Trigger", isOn: $vm.wakeChimeEnabled)
                        .onChange(of: vm.wakeChimeEnabled) { _, _ in vm.persistAndNotify() }

                    Toggle("Voice Barge-In (interrupt Pip by speaking)", isOn: $vm.bargeInEnabled)
                        .onChange(of: vm.bargeInEnabled) { _, _ in vm.persistAndNotify() }

                    Toggle("Smooth Audio Ducking (lower Pip's voice while detecting speech)", isOn: $vm.ttsDuckingEnabled)
                        .onChange(of: vm.ttsDuckingEnabled) { _, _ in vm.persistAndNotify() }
                }
                .padding(8)
            }

            GroupBox("Neural Text-to-Speech (TTS)") {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("TTS Engine", selection: $vm.ttsProvider) {
                        ForEach(TTSProviderChoice.allCases, id: \.self) { p in
                            Text(p.displayName).tag(p)
                        }
                    }
                    .onChange(of: vm.ttsProvider) { _, _ in vm.persistAndNotify() }

                    HStack {
                        Picker("Neural Voice", selection: $vm.ttsVoiceName) {
                            ForEach(PipSettings.neuralVoiceCatalog) { option in
                                Text(option.displayLabel).tag(option.name)
                            }
                        }
                        .onChange(of: vm.ttsVoiceName) { _, _ in vm.persistAndNotify() }

                        Button("Preview Voice") {
                            vm.onPreviewVoice?("Hi! I'm Pip. Your macOS API and WebSocket checks passed in 42ms at 24kHz.")
                        }
                    }

                    HStack {
                        Text("Speaking Speed: \(String(format: "%.2fx", vm.ttsSpeed))")
                            .frame(width: 155, alignment: .leading)
                        Slider(value: $vm.ttsSpeed, in: Double(TTSConfig.minSpeed)...Double(TTSConfig.maxSpeed))
                            .onChange(of: vm.ttsSpeed) { _, _ in vm.persistAndNotify() }
                    }

                    HStack {
                        Text("Output Volume: \(Int((vm.ttsVolume * 100).rounded()))%")
                            .frame(width: 155, alignment: .leading)
                        Slider(value: $vm.ttsVolume, in: 0.0...1.0)
                            .onChange(of: vm.ttsVolume) { _, _ in vm.persistAndNotify() }
                    }

                    HStack {
                        Text("Pronunciations:")
                        TextField("Canva=Can-vah, Pip=Pip", text: $vm.pronunciationOverridesText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { vm.persistAndNotify() }
                            .onChange(of: vm.pronunciationOverridesText) { _, _ in vm.commitTextSoon() }
                    }
                }
                .padding(8)
            }
        }
    }

    private func usageBlock(title: String, rows: [UsageRow]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.subheadline.bold())
            if rows.isEmpty {
                Text("No Gemini requests yet.").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(rows) { row in
                    HStack(alignment: .firstTextBaseline) {
                        Text(row.model).font(.caption.monospaced())
                        Spacer()
                        Text(row.text).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: 4. Intelligence & Tools

    private var intelligencePane: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Intelligence, Execution & Live Data").font(.title2.bold())

            GroupBox("AI Brain & Gemini API Key") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Allow Internet (Gemini, Live Weather, Search Grounding)", isOn: $vm.allowInternet)
                        .onChange(of: vm.allowInternet) { _, _ in vm.persistAndNotify() }

                    Picker("Model", selection: $vm.geminiModel) {
                        ForEach(PipSettings.geminiModelChoices) { m in
                            Text("\(m.name) — \(m.note)").tag(m.id)
                        }
                        if !PipSettings.geminiModelChoices.contains(where: { $0.id == vm.geminiModel }) {
                            Text("Custom: \(vm.geminiModel)").tag(vm.geminiModel)
                        }
                    }
                    .onChange(of: vm.geminiModel) { _, _ in vm.persistAndNotify() }

                    HStack {
                        Text("Custom model id:")
                        TextField(PipSettings.defaultGeminiModel, text: $vm.geminiModel)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { vm.persistAndNotify() }
                            .onChange(of: vm.geminiModel) { _, _ in vm.commitTextSoon() }
                    }

                    Divider()
                    HStack {
                        SecureField(vm.hasStoredKey ? "API Key saved in Keychain (paste to replace)" : "Paste Gemini API key…",
                                    text: $vm.apiKeyInput)
                            .textFieldStyle(.roundedBorder)
                        Button("Save Key") { vm.saveAPIKey() }
                            .disabled(vm.apiKeyInput.trimmingCharacters(in: .whitespaces).isEmpty)
                        if vm.hasStoredKey {
                            Button("Remove", role: .destructive) { vm.removeAPIKey() }
                        }
                    }
                    if !vm.apiKeyStatus.isEmpty {
                        Text(vm.apiKeyStatus).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(8)
            }

            GroupBox("Gemini Usage (counted by Pip on this Mac)") {
                VStack(alignment: .leading, spacing: 8) {
                    usageBlock(title: "Today", rows: vm.usageToday)
                    usageBlock(title: "Last 30 days", rows: vm.usageAll)
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        let reset = QuotaReset.next(after: context.date)
                        HStack {
                            Image(systemName: "timer")
                            Text("Free quota resets in \(QuotaReset.remainingText(until: reset, now: context.date)) (at \(QuotaReset.clockText(reset, in: .current)) your time)")
                                .font(.callout.bold())
                        }
                    }
                    Text("Cost so far: $0.00. Pip only uses the free tier, so nothing is charged. Google does not tell apps how much free quota is left; the daily limit resets at midnight Pacific time. Check aistudio.google.com/usage for Google's own numbers.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }

            GroupBox("Direct Execution & Safety Tiers") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Automation Policy", selection: $vm.executionMode) {
                        ForEach(ExecutionSafetyMode.allCases, id: \.self) { m in
                            Text(m.displayName).tag(m)
                        }
                    }
                    .onChange(of: vm.executionMode) { _, _ in vm.persistAndNotify() }
                    Text("Tier 3 actions (sending, deleting, paying, quitting apps, and password fields) are always protected in code.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(8)
            }

            GroupBox("Live Weather, Geolocation & Search Grounding") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Live Weather (Open-Meteo, free & keyless)", isOn: $vm.weatherEnabled)
                        .onChange(of: vm.weatherEnabled) { _, _ in vm.persistAndNotify() }
                    Toggle("IP Geolocation Fallback (when macOS Location is off)", isOn: $vm.ipGeoFallback)
                        .onChange(of: vm.ipGeoFallback) { _, _ in vm.persistAndNotify() }
                    Toggle("Gemini Google Search Grounding", isOn: $vm.googleSearchGrounding)
                        .onChange(of: vm.googleSearchGrounding) { _, _ in vm.persistAndNotify() }
                    Picker("Temperature Unit", selection: $vm.temperatureUnit) {
                        Text("Celsius (°C)").tag(TemperatureUnit.celsius)
                        Text("Fahrenheit (°F)").tag(TemperatureUnit.fahrenheit)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: vm.temperatureUnit) { _, _ in vm.persistAndNotify() }

                    HStack {
                        Text("Manual Home City Override:")
                        TextField("Optional (e.g. Jakarta, Tokyo)", text: $vm.manualLocationCity)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { vm.persistAndNotify() }
                            .onChange(of: vm.manualLocationCity) { _, _ in vm.commitTextSoon() }
                    }
                }
                .padding(8)
            }
        }
    }

    // MARK: 5. Appearance & HUD

    private var appearancePane: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Appearance & Stationary Output Panel").font(.title2.bold())

            GroupBox("Theme (Applies to Control Center & Output Panel)") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Theme", selection: $vm.theme) {
                        ForEach(PipThemeChoice.allCases, id: \.self) { t in
                            Text(t.displayName).tag(t)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: vm.theme) { _, _ in vm.persistAndNotify() }

                    if vm.theme == .custom {
                        HStack(spacing: 10) {
                            Text("Custom Accent Hex:")
                            TextField("#3B82F6", text: $vm.customAccentHex)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 110)
                                .onSubmit { vm.persistAndNotify() }
                                .onChange(of: vm.customAccentHex) { _, _ in vm.commitTextSoon() }
                            ForEach(["#3B82F6", "#10B981", "#8B5CF6", "#F43F5E", "#F59E0B"], id: \.self) { hex in
                                let rgb = PipThemePalette.rgb(fromHex: hex) ?? PipRGB(0.23, 0.51, 0.96)
                                Circle()
                                    .fill(Color(red: rgb.r, green: rgb.g, blue: rgb.b))
                                    .frame(width: 18, height: 18)
                                    .overlay(Circle().strokeBorder(.primary.opacity(vm.customAccentHex.caseInsensitiveCompare(hex) == .orderedSame ? 0.9 : 0.2), lineWidth: 2))
                                    .onTapGesture {
                                        vm.customAccentHex = hex
                                        vm.persistAndNotify()
                                    }
                            }
                        }
                    }
                }
                .padding(8)
            }

            GroupBox("Output Panel Position & Behavior") {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Anchor Position", selection: $vm.panelAnchor) {
                        ForEach(OutputPanelAnchor.allCases, id: \.self) { a in
                            Text(a.displayName).tag(a)
                        }
                    }
                    .onChange(of: vm.panelAnchor) { _, _ in vm.persistAndNotify() }

                    HStack {
                        Text("Font Size: \(Int(vm.panelFontSize)) pt")
                        Slider(value: $vm.panelFontSize, in: 11...20, step: 1)
                            .onChange(of: vm.panelFontSize) { _, _ in vm.persistAndNotify() }
                    }
                    HStack {
                        Text("Opacity: \(Int(vm.panelOpacity * 100))%")
                        Slider(value: $vm.panelOpacity, in: 0.65...1.0)
                            .onChange(of: vm.panelOpacity) { _, _ in vm.persistAndNotify() }
                    }
                    HStack {
                        Text(vm.panelAutoHide == 0 ? "Auto-Hide: Never" : "Auto-Hide: \(Int(vm.panelAutoHide))s")
                        Slider(value: $vm.panelAutoHide, in: 0...30, step: 2)
                            .onChange(of: vm.panelAutoHide) { _, _ in vm.persistAndNotify() }
                    }
                }
                .padding(8)
            }
        }
    }

    // MARK: 6. Diagnostics & Companion

    private var diagnosticsPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Diagnostics, Privacy & Mobile Companion").font(.title2.bold())

            GroupBox("Active NetworkPolicy Allowlist") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Loopback (127.0.0.1 / localhost): this Mac only")
                        .font(.caption.monospaced())
                    if vm.permittedHosts.isEmpty {
                        Text("External HTTPS hosts: NONE (Allow Internet is off)")
                            .font(.caption.monospaced()).foregroundStyle(.green)
                    } else {
                        ForEach(vm.permittedHosts, id: \.self) { host in
                            Text("HTTPS Allowed: \(host)").font(.caption.monospaced()).foregroundStyle(.orange)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }

            GroupBox("Mobile Companion Bridge (iOS & Android LAN)") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Enable LAN Companion Server (Bonjour _pip-companion._tcp)", isOn: $vm.companionEnabled)
                        .onChange(of: vm.companionEnabled) { _, on in
                            vm.persistAndNotify()
                            vm.onCompanionToggled?(on, vm.companionPort)
                            vm.refreshAll()
                        }
                    if vm.companionEnabled && !vm.companionQRURI.isEmpty {
                        Text("Pairing URI (scan or paste in Pip Mobile):")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Text(vm.companionQRURI)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .lineLimit(2)
                            Spacer()
                            Button("Copy URI") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(vm.companionQRURI, forType: .string)
                            }
                        }
                    }
                }
                .padding(8)
            }

            GroupBox("Logs & Telemetry") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Toggle("Debug Mode (save clips & screenshots)", isOn: $vm.debugMode)
                            .onChange(of: vm.debugMode) { _, _ in vm.persistAndNotify() }
                        Spacer()
                        Button("Open Logs Folder") {
                            NSWorkspace.shared.open(AppPaths.logsDir())
                        }
                        Button("Refresh") { vm.refreshAll() }
                    }
                    ScrollView {
                        Text(vm.recentLogs.suffix(60).joined(separator: "\n"))
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 170)
                    .padding(6)
                    .background(.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                }
                .padding(8)
            }
        }
    }
}

/// Manages the standalone Pip Control Center desktop window and dynamically elevates macOS activation
/// policy to `.regular` while open so users get full Cmd-Tab / keyboard menu support, returning to
/// `.accessory` (menu-bar only) when closed.
@MainActor
public final class ControlCenterWindowController: NSObject, NSWindowDelegate {
    public let viewModel: ControlCenterViewModel
    private var window: NSWindow?

    public init(viewModel: ControlCenterViewModel) {
        self.viewModel = viewModel
        super.init()
    }

    public func show(section: ControlCenterSection? = nil) {
        if let section { viewModel.selectedSection = section }
        // Become a regular app before the window exists. A window made by a menu-bar-only app floats over
        // other apps' full-screen spaces, where its dropdown menus never open.
        NSApp.setActivationPolicy(.regular)
        if window == nil {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 820, height: 580),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.title = "Pip Control Center"
            win.isReleasedWhenClosed = false
            win.delegate = self
            win.contentView = NSHostingView(rootView: ControlCenterView(vm: viewModel))
            win.center()
            self.window = win
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        viewModel.startLiveRefresh()
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        viewModel.refreshAll()
    }

    public func windowWillClose(_ notification: Notification) {
        viewModel.commitPendingText()
        viewModel.stopLiveRefresh()
        NSApp.setActivationPolicy(.accessory)
    }
}
