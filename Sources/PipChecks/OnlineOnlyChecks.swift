import Foundation
import PipCore

/// Contracts for Pip having no offline model: what the user is told when Gemini can't answer, and the guards
/// that stop Pip from answering its own voice (the loop reported on 2026-12-17).
enum OnlineOnlyChecks {
    static func run() {
        Harness.run("EchoGuard") {
            let t0 = Date(timeIntervalSince1970: 2_000_000)
            var g = EchoGuard()
            expect(!g.isEcho("I'm sorry", now: t0), "echoNothingSaidYet")
            g.recordSpoken("I'm sorry, but I don't understand your request.", at: t0)

            // The loop seen in the log: Pip's own sentence, or a piece of it, comes back through the microphone.
            expect(g.isEcho("I'm sorry.", now: t0.addingTimeInterval(4)), "echoShortPiece")
            expect(g.isEcho("Understand your request.", now: t0.addingTimeInterval(4)), "echoTailPiece")
            expect(g.isEcho("I'm sorry, but I don't understand your...", now: t0.addingTimeInterval(4)), "echoLongPiece")
            expect(g.isEcho("I'M SORRY BUT I DON'T UNDERSTAND", now: t0.addingTimeInterval(4)), "echoIgnoresCase")

            // Real questions are never swallowed.
            expect(!g.isEcho("What is the weather in Surabaya?", now: t0.addingTimeInterval(4)), "notEchoNewQuestion")
            expect(!g.isEcho("Yes", now: t0.addingTimeInterval(4)), "notEchoShortWordNotSaid")
            expect(!g.isEcho("Sorry I'm", now: t0.addingTimeInterval(4)), "notEchoShortWordsOutOfOrder")
            expect(!g.isEcho("I don't understand why the weather is so hot today", now: t0.addingTimeInterval(4)),
                   "notEchoQuestionReusingFewWords")
            expect(!g.isEcho("", now: t0.addingTimeInterval(4)), "notEchoEmpty")

            // Only what was said a moment ago counts.
            expect(!g.isEcho("I'm sorry.", now: t0.addingTimeInterval(EchoGuard.window + 1)), "echoExpires")

            // Indonesian and Japanese: the one-word loop from the log, and a Japanese run.
            var id = EchoGuard()
            id.recordSpoken("Maksudnya start frame itu titik awal klip.", at: t0)
            expect(id.isEcho("Maksudnya...", now: t0.addingTimeInterval(3)), "echoOneWordIndonesian")
            expect(!id.isEcho("Apa maksud end frame?", now: t0.addingTimeInterval(3)), "notEchoIndonesianQuestion")
            var ja = EchoGuard()
            ja.recordSpoken("今日は晴れです。", at: t0)
            expect(ja.isEcho("晴れです", now: t0.addingTimeInterval(2)), "echoJapanese")

            // Several sentences count together; reset forgets them.
            g.recordSpoken("Try again in a moment.", at: t0.addingTimeInterval(2))
            expect(g.isEcho("Try again", now: t0.addingTimeInterval(3)), "echoSecondSentence")
            g.reset()
            expect(!g.isEcho("Try again", now: t0.addingTimeInterval(3)), "resetForgets")
        }

        Harness.run("BargeInNeedsMoreThanSpeakerLeak") {
            // The system voice reports no output level. Pip's voice reaches the microphone at about 0.1 RMS
            // (log, 2026-12-17), so that must not count as the user talking over Pip.
            var unmeasured = AudioDuckingController()
            var confirmed = false
            for step in 0..<8 {
                let d = unmeasured.evaluate(micRMS: 0.12, vadSpeechProb: 0.92, ttsActive: true, ttsOutputRMS: 0,
                                            nowMs: step * 80, bargeInEnabled: true, duckingEnabled: true, sensitivity: 0.6)
                if d == .confirmBargeIn { confirmed = true }
            }
            expect(!confirmed, "systemVoiceLeakDoesNotBargeIn")

            var loud = AudioDuckingController()
            var loudConfirmed = false
            for step in 0..<8 {
                let d = loud.evaluate(micRMS: 0.32, vadSpeechProb: 0.95, ttsActive: true, ttsOutputRMS: 0,
                                      nowMs: step * 80, bargeInEnabled: true, duckingEnabled: true, sensitivity: 0.6)
                if d == .confirmBargeIn { loudConfirmed = true }
            }
            expect(loudConfirmed, "loudUserStillBargesInOverSystemVoice")

            // A measured neural voice: leak at 1.7x the output level still does not barge in.
            var measured = AudioDuckingController()
            var measuredConfirmed = false
            for step in 0..<8 {
                let d = measured.evaluate(micRMS: 0.17, vadSpeechProb: 0.92, ttsActive: true, ttsOutputRMS: 0.10,
                                          nowMs: step * 80, bargeInEnabled: true, duckingEnabled: true, sensitivity: 0.6)
                if d == .confirmBargeIn { measuredConfirmed = true }
            }
            expect(!measuredConfirmed, "neuralVoiceLeakDoesNotBargeIn")
        }

        Harness.run("OfflineNotice") {
            let reasons = ["internet-off", "no-key", "offline", "backoff"]
            let messages = reasons.map { OfflineNotice.message(reason: $0) }
            expectEqual(Set(messages).count, 4, "noticeReasonsDiffer")
            expect(messages[0].contains("Allow Internet"), "noticeInternetOffSaysWhere")
            expect(messages[1].contains("API key"), "noticeNoKeySaysWhat")
            expect(messages[2].contains("offline"), "noticeOfflineSaysOffline")
            expect(messages.allSatisfy { !$0.lowercased().contains("ollama") && !$0.lowercased().contains("local model") },
                   "noticeNeverMentionsLocalModel")
            expect(OfflineNotice.message(for: .quota).contains("limit"), "noticeQuota")
            expect(OfflineNotice.message(for: .keyRejected).contains("API key"), "noticeKeyRejected")
            expectEqual(OfflineNotice.message(for: .timeout), OfflineNotice.message(reason: "backoff"), "noticeTimeoutIsGeneric")
        }

        Harness.run("QuotaAwareChoices") {
            let t0 = Date(timeIntervalSince1970: 3_000_000)
            var c = BrainChooser()
            let fb = ["gemini-4-hydrogen", "gemini-3-flash-preview"]
            expect(!c.modelQuotaActive("m1", now: t0), "modelQuotaStartsClear")
            expectEqual(c.availableModel(selected: "m1", fallbacks: fb, now: t0), "m1", "choosesSelectedFirst")
            c.recordModelQuota("m1", at: t0)
            expect(c.modelQuotaActive("m1", now: t0.addingTimeInterval(899)), "modelQuotaLasts15Min")
            expect(!c.modelQuotaActive("m1", now: t0.addingTimeInterval(901)), "modelQuotaEnds")
            expectEqual(c.availableModel(selected: "m1", fallbacks: fb, now: t0.addingTimeInterval(10)), "gemini-4-hydrogen", "movesToFirstFallback")
            c.recordModelQuota("gemini-4-hydrogen", at: t0)
            expectEqual(c.availableModel(selected: "m1", fallbacks: fb, now: t0.addingTimeInterval(10)), "gemini-3-flash-preview", "movesToSecondFallback")
            c.recordModelQuota("gemini-3-flash-preview", at: t0)
            expectEqual(c.availableModel(selected: "m1", fallbacks: fb, now: t0.addingTimeInterval(10)), nil, "noneLeftWhenAllUsedUp")
            expectEqual(c.availableModel(selected: "m1", fallbacks: fb, now: t0.addingTimeInterval(901)), "m1", "selectedReturnsAfterReset")
            expectEqual(ModelChain.order(selected: "gemini-4-hydrogen", fallbacks: fb), ["gemini-4-hydrogen", "gemini-3-flash-preview"], "chainHasNoDuplicates")
            expectEqual(ModelChain.order(selected: " ", fallbacks: ["a", "", "a"]), ["a"], "chainDropsBlanks")
            expectEqual(OfflineNotice.message(reason: "quota"), OfflineNotice.message(for: .quota), "pauseSaysQuota")
            expectEqual(OfflineNotice.message(reason: "key-rejected"), OfflineNotice.message(for: .keyRejected), "pauseSaysKeyRejected")
            expectEqual(NeuralTTSPause.seconds(for: GeminiError.failure(.quota)), NeuralTTSPause.quota, "voicePausesLongOnQuota")
            expectEqual(NeuralTTSPause.seconds(for: URLError(.timedOut)), NeuralTTSPause.other, "voicePausesShortOtherwise")
        }

        Harness.run("GeminiUsageCounts") {
            let sse = #"{"candidates":[{"content":{"parts":[{"text":"hi"}]}}],"usageMetadata":{"promptTokenCount":120,"candidatesTokenCount":30,"thoughtsTokenCount":10,"totalTokenCount":160}}"#
            expectEqual(GeminiProtocol.usage(fromEvent: Data(sse.utf8)), GeminiUsage(promptTokens: 120, outputTokens: 40), "usageParsed")
            expectEqual(GeminiProtocol.usage(fromEvent: Data(#"{"candidates":[]}"#.utf8)), nil, "usageAbsent")

            var l = UsageLedger()
            l.record(model: "a", usage: GeminiUsage(promptTokens: 1000, outputTokens: 500), day: "2026-12-17")
            l.record(model: "a", usage: nil, day: "2026-12-17")
            l.record(model: "b", usage: GeminiUsage(promptTokens: 10, outputTokens: 5), day: "2026-12-17")
            l.recordQuotaHit(model: "a", day: "2026-12-17")
            l.record(model: "a", usage: GeminiUsage(promptTokens: 200, outputTokens: 0), day: "2026-12-16")
            let today = l.rows(day: "2026-12-17")
            expectEqual(today.map(\.model), ["a", "b"], "busiestFirst")
            expectEqual(today[0].entry.requests, 2, "countsRequests")
            expectEqual(today[0].entry.tokens, 1500, "countsTokens")
            expectEqual(today[0].text, "2 requests · 1.5K tokens · free limit hit 1×", "rowText")
            expectEqual(l.rows(day: "2026-12-16").first?.entry.tokens, 200, "otherDaySeparate")
            expectEqual(l.rowsAllKept().first { $0.model == "a" }?.entry.requests, 3, "allKeptSums")
            expectEqual(UsageRow(model: "c", entry: UsageLedger.Entry(requests: 1)).text, "1 request · 0 tokens", "singularRequest")

            var old = UsageLedger()
            for d in 1...40 { old.record(model: "a", usage: nil, day: String(format: "2026-11-%02d", d)) }
            expectEqual(old.days.count, UsageLedger.keepDays, "keepsThirtyDays")
            let decoded = try! JSONDecoder().decode(UsageLedger.self, from: try! JSONEncoder().encode(l))
            expectEqual(decoded, l, "ledgerSurvivesSaving")

            let ids = PipSettings.geminiModelChoices.map(\.id)
            expect(ids.contains(PipSettings.defaultGeminiModel) && ids.contains(PipSettings.backupGeminiModel), "modelListHasMainAndBackup")
        }

        Harness.run("QuotaResetTime") {
            var pt = Calendar(identifier: .gregorian)
            pt.timeZone = QuotaReset.timeZone
            let now = pt.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 9, minute: 30))!
            let reset = QuotaReset.next(after: now)
            expectEqual(pt.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 0, minute: 0)), reset, "resetsAtNextPacificMidnight")
            expectEqual(QuotaReset.remainingText(until: reset, now: now), "14h 30m", "remainingHoursMinutes")
            expectEqual(QuotaReset.remainingText(until: reset, now: reset.addingTimeInterval(-90)), "1m", "remainingMinutes")
            expectEqual(QuotaReset.remainingText(until: reset, now: reset.addingTimeInterval(-20)), "under a minute", "remainingSeconds")
            expectEqual(QuotaReset.remainingText(until: reset, now: reset.addingTimeInterval(5)), "under a minute", "afterResetNeverNegative")
            let wib = TimeZone(secondsFromGMT: 7 * 3600)!
            expectEqual(QuotaReset.clockText(reset, in: wib), "15:00", "resetClockInJakarta")
            let justAfter = pt.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 0, minute: 0, second: 1))!
            expectEqual(QuotaReset.next(after: justAfter), reset, "justAfterMidnightGivesNextDay")
        }

        Harness.run("RetiredLocalModelSettings") {
            let suite = "pip.checks.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("qwen3-vl:2b-instruct", forKey: "model")
            defaults.set("localOnly", forKey: "brainMode")
            defaults.set("gemini-4-hydrogen", forKey: "geminiModel")
            let settings = PipSettings(defaults: defaults)
            settings.removeRetiredLocalModelKeys()
            expect(defaults.object(forKey: "model") == nil, "retiredModelForgotten")
            expect(defaults.object(forKey: "brainMode") == nil, "retiredModeForgotten")
            expectEqual(settings.geminiModel, "gemini-4-hydrogen", "geminiChoiceKeptUntilMigrated")
            settings.migrateGeminiModelToFlashLite()
            expectEqual(settings.geminiModel, "gemini-3.5-flash-lite", "hydrogenMovesToFlashLite")
            settings.geminiModel = "gemini-4-hydrogen"
            settings.migrateGeminiModelToFlashLite()
            expectEqual(settings.geminiModel, "gemini-4-hydrogen", "hydrogenChosenAgainIsRespected")
            settings.allowInternet = true
            expect(settings.enabledNetworkCapabilities.contains(.gemini), "geminiAllowedWhenInternetOn")
        }
    }
}
