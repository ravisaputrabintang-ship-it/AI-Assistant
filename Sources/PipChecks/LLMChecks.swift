import Foundation
import PipCore
import PipEngine

enum LLMChecks {
    static func run() {
        Harness.run("ScreenRouter") {
            expect(ScreenRouter.obviouslyAboutScreen("What is on my screen right now?"), "routeKeyword en")
            expect(ScreenRouter.obviouslyAboutScreen("Apa yang ada di layar saya?"), "routeKeyword id")
            expect(ScreenRouter.obviouslyAboutScreen("今、私の画面には何が表示されていますか?"), "routeKeyword ja")
            expect(!ScreenRouter.obviouslyAboutScreen("1 tambah 1 berapa?"), "routeKeyword none")
            expect(!ScreenRouter.obviouslyAboutScreen("Explain how screenplays are written"), "routeKeyword wholeWord")
        }

        Harness.run("LocalOnly") {
            for ok in ["http://127.0.0.1:11434/api/chat", "http://localhost:11434", "http://[::1]:11434"] {
                expect(LocalOnly.isAllowed(URL(string: ok)!), "localOnly allows \(ok)")
            }
            for bad in ["https://ollama.com", "http://127.0.0.1.evil.com", "https://127.0.0.1:11434"] {
                expect(!LocalOnly.isAllowed(URL(string: bad)!), "localOnly blocks \(bad)")
            }
        }

        Harness.run("NetworkPolicy") {
            let g = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/x:streamGenerateContent")!
            expect(NetworkPolicy.isAllowed(g, internetAllowed: true), "policyGeminiWhenAllowed")
            expect(!NetworkPolicy.isAllowed(g, internetAllowed: false), "policyGeminiBlockedWhenOff")
            expect(!NetworkPolicy.isAllowed(URL(string: "http://generativelanguage.googleapis.com/x")!, internetAllowed: true),
                   "policyGeminiNeedsHTTPS")
            expect(!NetworkPolicy.isAllowed(URL(string: "https://evil.example.com/x")!, internetAllowed: true),
                   "policyOtherHostBlocked")
            expect(!NetworkPolicy.isAllowed(URL(string: "https://generativelanguage.googleapis.com.evil.com/x")!, internetAllowed: true),
                   "policyLookalikeBlocked")
            expect(NetworkPolicy.isAllowed(URL(string: "http://127.0.0.1:11434/api/chat")!, internetAllowed: false),
                   "policyLocalhostAlways")
            expect(!LocalOnly.isAllowed(g), "localOnlyStillBlocksGemini")
        }

        Harness.run("PromptBuilder") {
            let sys = PromptBuilder.messages(history: [], userText: "Apa ini?", languageName: "Indonesian",
                                             imageBase64: "AAA", placement: .system)
            expect(sys[0].content.hasPrefix("Always reply in the user's language: Indonesian."), "promptSystem first line")
            expectEqual(sys.last?.images, ["AAA"], "promptSystem image")
            expect(sys.last?.content.hasSuffix("(Reply in Indonesian.)") == true, "promptSystem reply hint")

            let after = PromptBuilder.messages(history: [], userText: "Apa ini?", languageName: "Indonesian",
                                               imageBase64: "AAA", placement: .afterImage)
            expect(!after[0].content.contains("Always reply"), "promptAfterImage no language in system")
            expect(after.last?.content.hasSuffix("(Reply in Indonesian.)") == true, "promptAfterImage reply hint")

            let noScreen = PromptBuilder.messages(history: [], userText: "Hi", languageName: "English",
                                                  imageBase64: nil, placement: .system)
            expect(!noScreen[0].content.contains("screenshot"), "promptNoScreenDropsScreenSentences")
            expectEqual(noScreen.last?.images, nil, "promptNoScreen no images")

            expect(!noScreen[0].content.contains("misheard"), "promptNoAlwaysOnMisheardHint")
            expect(!noScreen.last!.content.contains("unclearly"), "promptClearHasNoHint")
            let unclear = PromptBuilder.messages(history: [], userText: "satu tomu satu raba", languageName: "Indonesian",
                                                 imageBase64: nil, placement: .afterImage, unclear: true)
            expect(unclear.last!.content.contains("unclearly"), "promptUnclearHint")
            expect(unclear.last!.content.hasSuffix("(Reply in Indonesian.)"), "promptUnclearStillReplyHint")
            expect(PromptBuilder.isUnclear(confidence: 0.48), "unclearLowConfidence")
            expect(!PromptBuilder.isUnclear(confidence: 0.74), "unclearNormalConfidence")
            expect(!PromptBuilder.isUnclear(confidence: nil), "unclearUnknownConfidence")

            let hist = [ChatMessage(role: "user", content: "Can you make something?"),
                        ChatMessage(role: "assistant", content: "Sure! What do you want to make?")]
            let follow = PromptBuilder.messages(history: hist, userText: "Maybe a poster design", languageName: "English",
                                                imageBase64: nil, placement: .afterImage)
            expectEqual(follow.map(\.role), ["system", "user", "assistant", "user"], "promptHistoryOrder")
        }

        Harness.run("ScreenRouterGate") {
            expect(ScreenRouter.obviouslyAboutScreen("Apa di skrim saya?"), "keywordSkrim")
            expect(ScreenRouter.obviouslyAboutScreen("Apa yang ada di skrin?"), "keywordSkrin")
            for q in ["Write a reply to this email", "Where is the save button?", "Apa yang harus saya klik di sini?",
                      "Jelaskan grafik ini", "このボタンは何?", "Is this website safe?", "What app is open?",
                      "What am I looking at?", "Translate this paragraph for me"] {
                expect(ScreenRouter.mightBeAboutScreen(q), "gateKeeps \(q)")
            }
            for q in ["Can you please write me a docs?", "Maybe like a poster design", "Bisa bikin desain poster?",
                      "ポスターのデザインを作って", "Berapa jarak bumi ke bulan?", "How tall is Mount Fuji?",
                      "What is 12 times 7?", "Tolong tulis surat lamaran kerja", "今日は何曜日?", "Thistle is a plant"] {
                expect(!ScreenRouter.mightBeAboutScreen(q), "gateSkips \(q)")
            }
        }

        Harness.run("ChatHistory") {
            let t0 = Date(timeIntervalSince1970: 1_000_000)
            var h = ChatHistory()
            expect(h.messages(at: t0).isEmpty, "historyStartsEmpty")
            h.record(user: "Can you make something?", assistant: "Sure! What do you want to make?", at: t0)
            expectEqual(h.messages(at: t0.addingTimeInterval(30)).map(\.content),
                        ["Can you make something?", "Sure! What do you want to make?"], "historyKeepsTurn")
            for i in 1...10 { h.record(user: "q\(i)", assistant: "a\(i)", at: t0.addingTimeInterval(Double(i))) }
            let kept = h.messages(at: t0.addingTimeInterval(20))
            expectEqual(kept.count, ChatHistory.maxTurns * 2, "historyCapped")
            expectEqual(kept.last?.content, "a10", "historyNewestLast")
            expect(h.messages(at: t0.addingTimeInterval(10 + ChatHistory.idleReset + 1)).isEmpty, "historyIdleReset")
            var e = ChatHistory()
            e.record(user: "hello", assistant: "  ", at: t0)
            expect(e.messages(at: t0).isEmpty, "historySkipsEmptyAnswer")
            e.record(user: "hello", assistant: "hi", at: t0)
            e.clear()
            expect(e.messages(at: t0).isEmpty, "historyClear")
        }
    }
}

enum RepetitionChecks {
    static func run() {
        Harness.run("RepetitionGuard") {
            let loop = (["tomu", "tumbuh", "kaki", "tangan", "wajah", "hati", "jiwa", "nafas", "suara", "cinta", "mata", "rasa"])
                .map { "satu \($0) satu raba" }.joined(separator: "\n")
            expect(RepetitionGuard.isLooping(loop), "repeatCatchesSatuRaba")
            expect(RepetitionGuard.isLooping(String(repeating: "Ha! ", count: 45)), "repeatCatchesSameWord")
            expect(RepetitionGuard.isLooping(String(repeating: "はい、", count: 30)), "repeatCatchesJapanese")
            expect(RepetitionGuard.isLooping("Okay.\nOkay.\nOkay.\nOkay."), "repeatCatchesSameShortLine")

            let en = "The capital of Japan is Tokyo. It has been the seat of government since 1868, when the emperor moved "
                + "there from Kyoto. Today the greater Tokyo area is home to about thirty seven million people, which makes "
                + "it the largest metropolitan area in the world. You can reach it from most big cities by train or plane."
            let id = "Ibu kota Jepang adalah Tokyo. Kota ini menjadi pusat pemerintahan sejak tahun 1868, saat kaisar pindah "
                + "dari Kyoto. Sekarang wilayah Tokyo dan sekitarnya dihuni sekitar tiga puluh tujuh juta orang, jadi ini "
                + "kawasan kota terbesar di dunia. Anak-anak sekolah di sana belajar bahasa Inggris dan bahasa Jepang."
            let ja = "日本の首都は東京です。一八六八年に天皇が京都から移ってから、政治の中心になりました。今では首都圏に"
                + "約三千七百万人が住んでいて、世界で一番大きな都市圏です。新幹線や飛行機で多くの都市から行けます。"
            let steps = "1. Klik tombol Pengaturan.\n2. Klik tombol Privasi.\n3. Klik tombol Mikrofon.\n4. Nyalakan Pip.\n"
                + "5. Klik tombol Kembali.\n6. Klik tombol Selesai."
            let math = "1 + 1 = 2, 2 + 2 = 4, 3 + 3 = 6, 4 + 4 = 8, 5 + 5 = 10, 6 + 6 = 12, 7 + 7 = 14, 8 + 8 = 16."
            for (name, text) in [("En", en), ("Id", id), ("Ja", ja), ("Steps", steps), ("Math", math)] {
                var cut = false
                for end in text.indices where RepetitionGuard.isLooping(String(text[..<end])) { cut = true; break }
                expect(!cut, "repeatKeepsNormal\(name)")
            }
        }
    }
}
