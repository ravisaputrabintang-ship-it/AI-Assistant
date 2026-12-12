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

        // Values from the user's own clips (2026-12-12): whisper judged their English as Indonesian
        // (96%) but wrote English text; and judged their Indonesian as English at only 33%.
        Harness.run("LanguageCheck") {
            let langs = ["en", "id", "ja"]
            expectEqual(LanguageCheck.textLanguage(current: "id", text: "What is the capital of Japan?",
                                                   hypotheses: ["en": 1.0, "id": 0.0], preferred: langs),
                        "en", "textOverridesAudio")
            expectEqual(LanguageCheck.textLanguage(current: "en", text: "Test test test",
                                                   hypotheses: ["en": 0.23, "id": 0.77], preferred: langs),
                        nil, "textUnsureKeepsAudio")
            expectEqual(LanguageCheck.textLanguage(current: "id", text: "Bisa ceritakan tentang Yogyakarta?",
                                                   hypotheses: ["id": 1.0], preferred: langs),
                        nil, "textSameLanguage")
            expectEqual(LanguageCheck.textLanguage(current: "en", text: "Wie spät ist es jetzt bitte?",
                                                   hypotheses: ["de": 0.99], preferred: langs),
                        nil, "textOtherLanguageIgnored")
            expectEqual(LanguageCheck.textLanguage(current: "id", text: "OK yes",
                                                   hypotheses: ["en": 1.0], preferred: langs),
                        nil, "textTooShort")

            expectEqual(LanguageCheck.homeLanguageToTry(probabilities: ["en": 0.33, "ru": 0.19, "pt": 0.06],
                                                        chosen: "en", home: "id"),
                        "id", "unsureTriesHome")
            expectEqual(LanguageCheck.homeLanguageToTry(probabilities: ["en": 0.51, "id": 0.45],
                                                        chosen: "en", home: "id"),
                        nil, "fairlySureKeepsChoice")
            expectEqual(LanguageCheck.homeLanguageToTry(probabilities: ["id": 0.3, "ms": 0.2],
                                                        chosen: "id", home: "id"),
                        nil, "alreadyHome")
            expectEqual(LanguageCheck.homeLanguageToTry(probabilities: ["en": 0.3], chosen: "en", home: nil),
                        nil, "noHomeLanguage")

            expect(LanguageCheck.acceptsHomeTranscript(home: "id", text: "Berapa sel 12 kalituju?",
                                                       hypotheses: ["id": 1.0]), "homeTranscriptAccepted")
            // Forcing Indonesian on English speech usually just gives English back: not accepted.
            expect(!LanguageCheck.acceptsHomeTranscript(home: "id", text: "What is the capital of Japan?",
                                                        hypotheses: ["en": 1.0]), "homeTranscriptRejected")

            expectEqual(LanguageCheck.homeLanguage(systemLanguages: ["id-ID", "en-ID"], preferred: langs),
                        "id", "homeFromSystem")
            expectEqual(LanguageCheck.homeLanguage(systemLanguages: ["fr-FR", "en-US"], preferred: langs),
                        "en", "homeSkipsUnspoken")
            expectEqual(LanguageCheck.homeLanguage(systemLanguages: ["fr-FR"], preferred: langs),
                        nil, "homeNone")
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
