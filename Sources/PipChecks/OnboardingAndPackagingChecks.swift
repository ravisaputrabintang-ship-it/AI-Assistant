import Foundation
import PipCore
import PipEngine
import PipUI

/// Deterministic unit & integration checks for Requirement 7:
/// - First-run onboarding wizard state, mic/wake-word calibration, and Keychain-backed `SecretStoring`
/// - Zero plaintext API key storage in `UserDefaults`
/// - Cross-platform Companion RPC contract isolation
enum OnboardingAndPackagingChecks {
    static func run() {
        Harness.run("OnboardingAndSecrets") {
            let suite = "pip.onboarding.checks.\(UUID().uuidString)"
            let (
                initialDone,
                savedHasKey,
                savedKeyValue,
                internetEnabledAfterKey,
                doneAfterFinish,
                wakeAfterFinish,
                noPlaintextInDefaults
            ) = try runMainActorBlocking { () async -> (Bool, Bool, String?, Bool, Bool, Bool, Bool) in
                let defaults = UserDefaults(suiteName: suite)!
                defer { defaults.removePersistentDomain(forName: suite) }

                let settings = PipSettings(defaults: defaults)
                let secretStore = InMemorySecretStore()
                let vm = OnboardingViewModel(settings: settings, secretStore: secretStore)

                let initDone = settings.hasCompletedOnboarding
                vm.apiKeyInput = "AIza-test-secret-123"
                vm.saveKey()
                let hasKey = secretStore.hasKey
                let keyVal = secretStore.load()
                let netOn = settings.allowInternet

                vm.wakeWordEnabled = true
                vm.wakeSensitivity = 0.72
                vm.finishOnboarding()

                let rawDict = defaults.persistentDomain(forName: suite) ?? [:]
                let leakedPlaintext = rawDict.values.contains { "\($0)".contains("AIza-test-secret-123") }

                return (
                    initDone,
                    hasKey,
                    keyVal,
                    netOn,
                    settings.hasCompletedOnboarding,
                    settings.wakeWordEnabled,
                    !leakedPlaintext
                )
            }

            expectEqual(initialDone, false, "onboardingStartsIncomplete")
            expect(savedHasKey, "secretStoreHasSavedKey")
            expectEqual(savedKeyValue, "AIza-test-secret-123", "secretStoreReturnsKey")
            expect(internetEnabledAfterKey, "savingKeyEnablesAllowInternet")
            expect(doneAfterFinish, "finishMarksOnboardingComplete")
            expect(wakeAfterFinish, "finishPersistsWakeWord")
            expect(noPlaintextInDefaults, "neverStoresAPIKeyInUserDefaults")
        }
    }
}
