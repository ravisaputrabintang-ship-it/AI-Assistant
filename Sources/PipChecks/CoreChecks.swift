import Foundation
import PipCore

enum CoreChecks {
    static func run() {
        Harness.run("AppPaths") {
            let home = URL(fileURLWithPath: "/Users/x")
            expectEqual(AppPaths.logsDir(home: home).path, "/Users/x/Library/Logs/Pip", "appPathsUnderHome logs")
            expectEqual(AppPaths.modelsDir(home: home).path,
                        "/Users/x/Library/Application Support/Pip/models", "appPathsUnderHome models")
            expectEqual(AppPaths.debugDir(home: home).path,
                        "/Users/x/Library/Application Support/Pip/debug", "appPathsUnderHome debug")
        }

        Harness.run("PipSettings") {
            let suite = "pip.checks.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }

            let settings = PipSettings(defaults: defaults)
            expectEqual(settings.debugMode, false, "settingsDefaults debugMode")
            expectEqual(settings.model, "qwen3-vl:4b-instruct", "settingsDefaults model")
            expectEqual(settings.preferredLanguages, ["en", "id"], "settingsDefaults languages")
            expectEqual(settings.hotkey, .optionSpace, "settingsDefaults hotkey")

            settings.preferredLanguages = ["en", "id", "ja"]
            settings.hotkey = .controlOptionSpace
            let reread = PipSettings(defaults: defaults)
            expectEqual(reread.preferredLanguages, ["en", "id", "ja"], "settingsRoundTrip languages")
            expectEqual(reread.hotkey, .controlOptionSpace, "settingsRoundTrip hotkey")
        }
    }
}
