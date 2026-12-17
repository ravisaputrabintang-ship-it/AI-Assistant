import AppKit
import PipCore
import PipEngine
import PipUI

/// Thin macOS application delegate (~130 LOC). Owns only lifecycle, the menu-bar `NSStatusItem`,
/// and the standalone `ControlCenterWindowController`. All AI/audio/automation orchestration lives in `PipCoordinator`.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let coordinator = PipCoordinator()
    private var controlCenter: ControlCenterWindowController!
    private var onboarding: OnboardingWindowController!
    private var statusItem: NSStatusItem!
    private let statusLine = NSMenuItem(title: "Pip — starting", action: nil, keyEquivalent: "")
    private let wakeWordItem = NSMenuItem(title: "Hands-Free Wake Word (\"Pip\")", action: #selector(toggleWakeWord), keyEquivalent: "")
    private let internetItem = NSMenuItem(title: "Allow Internet", action: #selector(toggleInternet), keyEquivalent: "")
    private let debugItem = NSMenuItem(title: "Debug Mode", action: #selector(toggleDebug), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let settings = coordinator.settings
        settings.migrateExecutionModeToAsk()
        settings.migrateGeminiModelToFlashLite()
        settings.removeRetiredLocalModelKeys()
        PipLog.debugEnabled = { settings.debugMode }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        PipLog.info("Pip \(version) started pid=\(getpid()) debug=\(settings.debugMode)")

        if DiagnosticsRunner.handleLaunchArgs(settings: settings, keyStore: coordinator.keyStore, overlay: coordinator.overlay) {
            return
        }

        setUpControlCenter()
        setUpStatusItem()

        coordinator.onStatusChanged = { [weak self] state, hotkeyLabel, brain in
            self?.statusLine.title = "Pip — \(state) · hold \(hotkeyLabel) · \(brain)"
            self?.syncMenuStates()
        }
        coordinator.onIconActiveChanged = { [weak self] active in
            self?.setIcon(active: active)
        }
        coordinator.onOpenControlCenter = { [weak self] section in
            self?.controlCenter.show(section: section)
        }

        coordinator.start()
        syncMenuStates()

        if !settings.hasCompletedOnboarding {
            showOnboardingWizard()
        } else if !Self.launchedAsLoginItem {
            openControlCenter()
        }
    }

    /// Opening Pip again (Spotlight, Finder) must show something: it has no Dock icon or main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        PipLog.info("reopen requested")
        controlCenter?.show(section: .overview)
        return false
    }

    /// True when macOS started Pip at login, where opening a window would be in the way.
    private static var launchedAsLoginItem: Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.shutdown()
        // Exit now: ggml's Metal cleanup aborts in exit() while the speech models are still loaded.
        UserDefaults.standard.synchronize()
        _exit(0)
    }

    private func setUpControlCenter() {
        let vm = ControlCenterViewModel(settings: coordinator.settings, keyStore: coordinator.keyStore)
        vm.levelProvider = { [weak self] in self?.coordinator.recorder.level ?? 0 }
        vm.onSettingsChanged = { [weak self] in
            self?.coordinator.applySettingsChanged()
            self?.syncMenuStates()
        }
        vm.onWakeWordToggled = { [weak self] enabled in self?.coordinator.setWakeWordEnabled(enabled) }
        vm.onHotkeyChanged = { [weak self] _ in self?.coordinator.registerHotkey() }
        vm.onInputDeviceChanged = { [weak self] uid in self?.coordinator.setInputDevice(uid) }
        vm.onPreviewVoice = { [weak self] text in self?.coordinator.previewVoice(text) }
        vm.onSubmitPrompt = { [weak self] text in self?.coordinator.submitTypedPrompt(text) }
        vm.onCompanionToggled = { [weak self] on, port in self?.coordinator.configureCompanionServer(enabled: on, port: port) }
        vm.onRequestLocationPermission = { [weak self] in self?.coordinator.locationProvider.requestAuthorization() }
        vm.onRefreshLiveInfo = { [weak self] in
            guard let self else { return ("-", "-", "") }
            return await self.coordinator.liveStatusSummary()
        }
        controlCenter = ControlCenterWindowController(viewModel: vm)
    }

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        setIcon(active: false)

        let menu = NSMenu()
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())

        let ccItem = NSMenuItem(title: "Open Control Center…", action: #selector(openControlCenter), keyEquivalent: ",")
        ccItem.target = self
        menu.addItem(ccItem)

        let permsItem = NSMenuItem(title: "Permissions…", action: #selector(openPermissions), keyEquivalent: "")
        permsItem.target = self
        menu.addItem(permsItem)

        let wizardItem = NSMenuItem(title: "Run Setup Wizard…", action: #selector(showOnboardingWizard), keyEquivalent: "")
        wizardItem.target = self
        menu.addItem(wizardItem)

        menu.addItem(.separator())

        wakeWordItem.target = self
        menu.addItem(wakeWordItem)

        let newChat = NSMenuItem(title: "New Chat", action: #selector(startNewChat), keyEquivalent: "")
        newChat.target = self
        menu.addItem(newChat)

        menu.addItem(.separator())

        internetItem.target = self
        menu.addItem(internetItem)

        let keyItem = NSMenuItem(title: "Gemini API Key…", action: #selector(showKeyWindow), keyEquivalent: "")
        keyItem.target = self
        menu.addItem(keyItem)

        debugItem.target = self
        menu.addItem(debugItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Pip", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        menu.delegate = self
        statusItem.menu = menu
        statusItem.isVisible = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            let w = self?.statusItem.button?.window
            PipLog.info("menu bar icon onscreen=\(w?.isVisible ?? false) occluded=\(!(w?.occlusionState.contains(.visible) ?? false)) x=\(Int(w?.frame.origin.x ?? -1))")
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        PipLog.info("menu bar menu opened")
        syncMenuStates()
    }

    private func syncMenuStates() {
        wakeWordItem.state = coordinator.settings.wakeWordEnabled ? .on : .off
        internetItem.state = coordinator.settings.allowInternet ? .on : .off
        debugItem.state = coordinator.settings.debugMode ? .on : .off
    }

    private func setIcon(active: Bool) {
        let name = active ? "waveform.circle.fill" : "waveform"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Pip")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    @objc private func openControlCenter() { controlCenter.show(section: .overview) }
    @objc private func openPermissions() { controlCenter.show(section: .permissions) }

    @objc private func showOnboardingWizard() {
        if onboarding == nil {
            let vm = OnboardingViewModel(settings: coordinator.settings, secretStore: coordinator.keyStore)
            vm.levelProvider = { [weak self] in self?.coordinator.recorder.level ?? 0 }
            vm.onSettingsChanged = { [weak self] in
                self?.coordinator.applySettingsChanged()
                self?.syncMenuStates()
            }
            vm.onWakeWordToggled = { [weak self] enabled in self?.coordinator.setWakeWordEnabled(enabled) }
            vm.onInputDeviceChanged = { [weak self] uid in self?.coordinator.setInputDevice(uid) }
            onboarding = OnboardingWindowController(viewModel: vm)
        }
        onboarding.show()
    }
    @objc private func startNewChat() { coordinator.startNewChat() }

    @objc private func toggleWakeWord() {
        coordinator.settings.wakeWordEnabled.toggle()
        coordinator.setWakeWordEnabled(coordinator.settings.wakeWordEnabled)
        syncMenuStates()
    }

    @objc private func toggleDebug() {
        coordinator.settings.debugMode.toggle()
        PipLog.info("debug mode \(coordinator.settings.debugMode ? "on" : "off")")
        syncMenuStates()
    }

    @objc private func toggleInternet() {
        coordinator.toggleAllowInternet { [weak self] in
            self?.openKeyWindow(turnOnAfterSave: true)
        }
        syncMenuStates()
    }

    @objc private func showKeyWindow() {
        openKeyWindow(turnOnAfterSave: false)
    }

    private func openKeyWindow(turnOnAfterSave: Bool) {
        GeminiKeyWindowController.show(
            store: coordinator.keyStore,
            onSaved: { [weak self] in
                self?.coordinator.onAPIKeySaved(turnOnInternet: turnOnAfterSave)
                self?.syncMenuStates()
            },
            onRemoved: { [weak self] in
                self?.coordinator.onAPIKeyRemoved()
                self?.syncMenuStates()
            }
        )
    }
}
