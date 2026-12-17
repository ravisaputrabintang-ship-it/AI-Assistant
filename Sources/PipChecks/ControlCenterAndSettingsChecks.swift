import Foundation
import PipCore
import PipEngine
import PipUI

/// Deterministic unit & integration checks for Requirement 5:
/// - Voice command routing ("Open Pip settings", "Open Pip voice settings", "Buka pengaturan Pip") -> `open_settings`
/// - Launch-at-login registration (`LoginItemManaging`)
/// - UI Theme presets (Light, Dark, Pip Gold, Custom hex accent)
/// - Full persistence across simulated app restarts (`UserDefaults` re-instantiation) via `ControlCenterViewModel`.
enum ControlCenterAndSettingsChecks {
    static func run() {
        runOpenSettingsVoiceRoutingChecks()
        runThemesAndLoginItemChecks()
        runRestartPersistenceChecks()
        runTypedTextSavedChecks()
    }

    /// A typed value must be kept even when the user never presses Return.
    private static func runTypedTextSavedChecks() {
        Harness.run("SettingsTypedTextSavedWithoutReturn") {
            let suite = "pip.control.center.text.\(UUID().uuidString)"
            let (city, saves) = try runMainActorBlocking { () async -> (String, Int) in
                let defaults = UserDefaults(suiteName: suite)!
                defer { defaults.removePersistentDomain(forName: suite) }
                let settings = PipSettings(defaults: defaults)
                let vm = ControlCenterViewModel(settings: settings, keyStore: GeminiKeyStore(service: "pip.test.noop.\(suite)"))
                var saves = 0
                vm.onSettingsChanged = { saves += 1 }
                vm.commitPendingText()
                vm.manualLocationCity = "Ban"
                vm.commitTextSoon()
                vm.manualLocationCity = "Bandung"
                vm.commitTextSoon()
                vm.commitPendingText()
                vm.commitPendingText()
                return (settings.manualLocationCity, saves)
            }
            expectEqual(city, "Bandung", "typedValueSaved")
            expectEqual(saves, 1, "savedOnce")
        }
    }

    private static func runOpenSettingsVoiceRoutingChecks() {
        Harness.run("OpenSettingsVoiceRouting") {
            let p1 = IntentContextRouter.route(utterance: "Open Pip settings", windowContext: nil)
            expectEqual(p1.localFastPath?.name, "open_settings", "openPipSettingsFastPath")
            expectEqual(p1.localFastPath?.stringArg("section"), "overview", "openPipSettingsDefaultSection")

            let p2 = IntentContextRouter.route(utterance: "Open Pip voice and audio settings", windowContext: nil)
            expectEqual(p2.localFastPath?.name, "open_settings", "openVoiceSettingsFastPath")
            expectEqual(p2.localFastPath?.stringArg("section"), "voice_audio", "openVoiceSettingsSection")

            let p3 = IntentContextRouter.route(utterance: "Open Pip permissions", windowContext: nil)
            expectEqual(p3.localFastPath?.name, "open_settings", "openPermissionsFastPath")
            expectEqual(p3.localFastPath?.stringArg("section"), "permissions", "openPermissionsSection")

            let p4 = IntentContextRouter.route(utterance: "Buka pengaturan Pip tema", windowContext: nil)
            expectEqual(p4.localFastPath?.name, "open_settings", "indonesianOpenSettingsFastPath")
            expectEqual(p4.localFastPath?.stringArg("section"), "appearance", "indonesianAppearanceSection")

            // Policy allows `open_settings` directly in `.direct` mode
            let verdict = ExecutionPolicy.evaluate(call: p1.localFastPath!, mode: .direct)
            expectEqual(verdict, .allowDirect, "openSettingsAllowedDirectly")

            // ToolRegistry exposes `open_settings` to Gemini as well
            let decls = ToolRegistry.geminiFunctionDeclarations(weatherEnabled: true, screenControlEnabled: true)
            let names = Set(decls.compactMap { $0["name"] as? String })
            expect(names.contains("open_settings"), "toolRegistryIncludesOpenSettings")
        }
    }

    private static func runThemesAndLoginItemChecks() {
        Harness.run("ThemesAndLoginItem") {
            let light = PipThemePalette.palette(for: .light, systemIsDark: true)
            let dark = PipThemePalette.palette(for: .dark, systemIsDark: false)
            expect(light.background.r > 0.9 && dark.background.r < 0.2, "lightAndDarkPalettesDistinct")

            let customGreen = PipThemePalette.palette(for: .custom, systemIsDark: false, customAccentHex: "#10B981")
            expectNear(customGreen.accent.g, 185.0 / 255.0, tol: 0.01, "customThemeParsesHexGreen")
            expect(!customGreen.usesCrownAccent, "customThemeNoCrown")

            let loginMgr = MockLoginItemManager(initialEnabled: false)
            expect(!loginMgr.isEnabled(), "loginItemStartsDisabled")
            expect(loginMgr.setEnabled(true) && loginMgr.isEnabled(), "loginItemEnables")
            expect(loginMgr.setEnabled(false) && !loginMgr.isEnabled(), "loginItemDisables")
            expectEqual(loginMgr.callHistory, [true, false], "loginItemRecordsTransitions")
        }
    }

    private static func runRestartPersistenceChecks() {
        Harness.run("SettingsRestartPersistence") {
            let suite = "pip.control.center.persist.\(UUID().uuidString)"
            let keySvc = "pip.test.noop.\(UUID().uuidString)"
            let (savedCalled, persisted) = try runMainActorBlocking { () async -> (Bool, (
                autoLogin: Bool,
                wakeWord: Bool,
                theme: PipThemeChoice,
                customHex: String,
                voice: String,
                speed: Float,
                volume: Float,
                micUID: String?,
                sensitivity: Double
            )) in
                let defaults1 = UserDefaults(suiteName: suite)!
                defer { defaults1.removePersistentDomain(forName: suite) }
                let keyStore = GeminiKeyStore(service: keySvc)
                var callbackFired = false
                let s1 = PipSettings(defaults: defaults1)
                let vm = ControlCenterViewModel(settings: s1, keyStore: keyStore)
                vm.onSettingsChanged = { callbackFired = true }

                vm.autoStartOnLogin = true
                vm.wakeWordEnabled = true
                vm.theme = .custom
                vm.customAccentHex = "#10B981"
                vm.ttsVoiceName = "Zephyr"
                vm.ttsSpeed = 1.35
                vm.ttsVolume = 0.68
                vm.selectedInputUID = "BuiltInMic-123"
                vm.wakeSensitivity = 0.78
                vm.persistAndNotify()

                // Simulate app restart: fresh UserDefaults handle + fresh PipSettings + fresh ControlCenterViewModel
                let defaults2 = UserDefaults(suiteName: suite)!
                let s2 = PipSettings(defaults: defaults2)
                let vmRestarted = ControlCenterViewModel(settings: s2, keyStore: keyStore)
                return (
                    callbackFired,
                    (
                        vmRestarted.autoStartOnLogin,
                        vmRestarted.wakeWordEnabled,
                        vmRestarted.theme,
                        vmRestarted.customAccentHex,
                        vmRestarted.ttsVoiceName,
                        Float(vmRestarted.ttsSpeed),
                        Float(vmRestarted.ttsVolume),
                        vmRestarted.selectedInputUID.isEmpty ? nil : vmRestarted.selectedInputUID,
                        vmRestarted.wakeSensitivity
                    )
                )
            }

            expect(savedCalled, "persistAndNotifyFiresCallback")
            expectEqual(persisted.autoLogin, true, "persistedAutoStartOnLogin")
            expectEqual(persisted.wakeWord, true, "persistedWakeWord")
            expectEqual(persisted.theme, .custom, "persistedCustomTheme")
            expectEqual(persisted.customHex, "#10B981", "persistedCustomHex")
            expectEqual(persisted.voice, "Zephyr", "persistedNeuralVoice")
            expectNear(Double(persisted.speed), 1.35, tol: 0.001, "persistedSpeakingSpeed")
            expectNear(Double(persisted.volume), 0.68, tol: 0.001, "persistedOutputVolume")
            expectEqual(persisted.micUID, "BuiltInMic-123", "persistedMicDeviceUID")
            expectNear(persisted.sensitivity, 0.78, tol: 0.001, "persistedWakeSensitivity")
        }
    }
}
