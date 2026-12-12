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
            expectEqual(settings.model, "qwen3-vl:2b-instruct", "settingsDefaults model")
            expectEqual(settings.preferredLanguages, ["en", "id", "ja"], "settingsDefaults languages")
            expectEqual(settings.hotkey, .optionSpace, "settingsDefaults hotkey")

            settings.preferredLanguages = ["en", "ja"]
            settings.hotkey = .controlOptionSpace
            let reread = PipSettings(defaults: defaults)
            expectEqual(reread.preferredLanguages, ["en", "ja"], "settingsRoundTrip languages")
            expectEqual(reread.hotkey, .controlOptionSpace, "settingsRoundTrip hotkey")
        }

        Harness.run("PipSettings online") {
            let suite = "pipchecks-\(UUID())"
            let fresh = UserDefaults(suiteName: suite)!
            defer { fresh.removePersistentDomain(forName: suite) }
            expectEqual(PipSettings(defaults: fresh).allowInternet, false, "internetOffByDefault")
            expectEqual(PipSettings(defaults: fresh).geminiModel, "gemini-3.5-flash-lite", "geminiModelDefault")
        }
    }
}
