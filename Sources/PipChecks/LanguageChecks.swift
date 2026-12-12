import PipCore

enum LanguageChecks {
    static func run() {
        Harness.run("LanguageChooser") {
            expectEqual(LanguageChooser.decide(probabilities: ["en": 0.9, "id": 0.05], preferred: ["en", "id"]),
                        LanguageDecision(code: "en", overridden: false), "chooserPreferredTop")
            expectEqual(LanguageChooser.decide(probabilities: ["ms": 0.7, "id": 0.25], preferred: ["en", "id"]),
                        LanguageDecision(code: "id", overridden: true), "chooserMalayToIndonesian")
            expectEqual(LanguageChooser.decide(probabilities: ["ms": 0.7, "id": 0.25], preferred: ["en", "ms"]),
                        LanguageDecision(code: "ms", overridden: false), "chooserMalayKept")
            expectEqual(LanguageChooser.decide(probabilities: ["de": 0.95, "en": 0.02], preferred: ["en", "id"]),
                        LanguageDecision(code: "de", overridden: false), "chooserOtherLanguageKept")
            expectEqual(LanguageChooser.decide(probabilities: ["nl": 0.5, "en": 0.4], preferred: ["en", "id"]),
                        LanguageDecision(code: "en", overridden: true), "chooserCloseGap")
            // Japanese is this install's third language.
            expectEqual(LanguageChooser.decide(probabilities: ["ja": 0.85, "zh": 0.1], preferred: ["en", "id", "ja"]),
                        LanguageDecision(code: "ja", overridden: false), "chooserJapaneseTop")
        }

        Harness.run("LanguageInfo") {
            expectEqual(LanguageInfo.englishName(for: "id"), "Indonesian", "languageNames id")
            expectEqual(LanguageInfo.englishName(for: "jw"), "Javanese", "languageNames jw")
            expectEqual(LanguageInfo.englishName(for: "ja"), "Japanese", "languageNames ja")
            expectEqual(LanguageInfo.ttsLanguage(for: "zh"), "zh-CN", "ttsLanguage zh")
            expectEqual(LanguageInfo.ttsLanguage(for: "ja"), "ja", "ttsLanguage ja passthrough")
        }
    }
}
