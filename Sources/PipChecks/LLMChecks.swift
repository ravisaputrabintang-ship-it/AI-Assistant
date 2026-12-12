import Foundation
import PipCore
import PipEngine

/// Stands in for Ollama inside URLSession, so the client is tested without any network.
final class StubURLProtocol: URLProtocol {
    enum Behavior {
        case chunks([String], status: Int = 200, thenError: URLError.Code? = nil)
        case fail(URLError.Code)
    }
    static var behavior: Behavior = .chunks([])
    static var requestCount = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.requestCount += 1
        switch Self.behavior {
        case .fail(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .chunks(let chunks, let status, let thenError):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/x-ndjson"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for c in chunks { client?.urlProtocol(self, didLoad: Data(c.utf8)) }
            if let thenError {
                // Fail a moment later, like a real dropped connection. If the error arrives in the
                // same instant as the data, URLSession reports the error before handing over the
                // buffered bytes, and the client can only say "not running" (known edge case).
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                    self.client?.urlProtocol(self, didFailWithError: URLError(thenError))
                }
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }
}

/// Runs async check code from the synchronous harness.
func blocking<T>(_ body: @escaping () async throws -> T) throws -> T {
    let done = DispatchSemaphore(value: 0)
    var result: Result<T, Error>!
    Task.detached {
        do { result = .success(try await body()) } catch { result = .failure(error) }
        done.signal()
    }
    done.wait()
    return try result.get()
}

enum LLMChecks {
    static func collect(_ client: OllamaClient) throws -> (text: String, last: ChatChunk?, error: Error?) {
        let request = ChatRequest(model: "m", messages: [ChatMessage(role: "user", content: "hi")])
        return try blocking {
            var text = ""
            var last: ChatChunk?
            do {
                for try await chunk in client.chat(request) {
                    text += chunk.message?.content ?? ""
                    last = chunk
                }
                return (text, last, nil)
            } catch {
                return (text, last, error)
            }
        }
    }

    static func run() {
        Harness.run("ScreenRouter") {
            expectEqual(ScreenRouter.parse("yes"), true, "routeParse yes")
            expectEqual(ScreenRouter.parse(" Yes."), true, "routeParse Yes.")
            expectEqual(ScreenRouter.parse("NO"), false, "routeParse NO")
            expectEqual(ScreenRouter.parse("No, it doesn't."), false, "routeParse No, ...")
            expectEqual(ScreenRouter.parse("maybe"), nil, "routeParse unclear")
            expectEqual(ScreenRouter.parse(""), nil, "routeParse empty")

            expect(ScreenRouter.obviouslyAboutScreen("What is on my screen right now?"), "routeKeyword en")
            expect(ScreenRouter.obviouslyAboutScreen("Apa yang ada di layar saya?"), "routeKeyword id")
            expect(ScreenRouter.obviouslyAboutScreen("今、私の画面には何が表示されていますか?"), "routeKeyword ja")
            expect(!ScreenRouter.obviouslyAboutScreen("1 tambah 1 berapa?"), "routeKeyword none")
            expect(!ScreenRouter.obviouslyAboutScreen("Explain how screenplays are written"), "routeKeyword wholeWord")

            let m = ScreenRouter.messages(question: "Apa ibu kota Jepang?")
            expectEqual(m.first?.role, "system", "routeMessages system first")
            expectEqual(m.last?.role, "user", "routeMessages question last")
            expect(m.last?.content.contains("\"Apa ibu kota Jepang?\"") == true, "routeMessages question quoted")
            expect(m.allSatisfy { $0.images == nil }, "routeMessages noImage")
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

        Harness.run("NDJSONLineBuffer") {
            var b = NDJSONLineBuffer()
            expectEqual(b.append(Data("{\"a\":1}\n{\"b\"".utf8)).count, 1, "ndjsonSplit first")
            expectEqual(b.append(Data(":2}\n".utf8)).map { String(decoding: $0, as: UTF8.self) },
                        ["{\"b\":2}"], "ndjsonSplit second")
            var c = NDJSONLineBuffer()
            _ = c.append(Data("{\"tail\":true}".utf8))
            expectEqual(c.flush().map { String(decoding: $0, as: UTF8.self) }, "{\"tail\":true}", "ndjsonFlush")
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

            // The misheard hint is per turn, only when whisper was very unsure (12/12: an always-on
            // hint made the 2b model answer "I didn't catch it" to clear questions).
            expect(!noScreen[0].content.contains("misheard"), "promptNoAlwaysOnMisheardHint")
            expect(!noScreen.last!.content.contains("unclearly"), "promptClearHasNoHint")
            let unclear = PromptBuilder.messages(history: [], userText: "satu tomu satu raba", languageName: "Indonesian",
                                                 imageBase64: nil, placement: .afterImage, unclear: true)
            expect(unclear.last!.content.contains("unclearly"), "promptUnclearHint")
            expect(unclear.last!.content.hasSuffix("(Reply in Indonesian.)"), "promptUnclearStillReplyHint")
            expect(PromptBuilder.isUnclear(confidence: 0.48), "unclearLowConfidence")
            expect(!PromptBuilder.isUnclear(confidence: 0.74), "unclearNormalConfidence")
            expect(!PromptBuilder.isUnclear(confidence: nil), "unclearUnknownConfidence")

            // History goes between the system prompt and the new question.
            let hist = [ChatMessage(role: "user", content: "Can you make something?"),
                        ChatMessage(role: "assistant", content: "Sure! What do you want to make?")]
            let follow = PromptBuilder.messages(history: hist, userText: "Maybe a poster design", languageName: "English",
                                                imageBase64: nil, placement: .afterImage)
            expectEqual(follow.map(\.role), ["system", "user", "assistant", "user"], "promptHistoryOrder")
        }

        Harness.run("ScreenRouterGate") {
            expect(ScreenRouter.obviouslyAboutScreen("Apa di skrim saya?"), "keywordSkrim")
            expect(ScreenRouter.obviouslyAboutScreen("Apa yang ada di skrin?"), "keywordSkrin")
            // Pointing or UI words: the model decides. Without them: no screen, no model call.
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
            // Only the last few turns are kept.
            for i in 1...10 { h.record(user: "q\(i)", assistant: "a\(i)", at: t0.addingTimeInterval(Double(i))) }
            let kept = h.messages(at: t0.addingTimeInterval(20))
            expectEqual(kept.count, ChatHistory.maxTurns * 2, "historyCapped")
            expectEqual(kept.last?.content, "a10", "historyNewestLast")
            // After a long pause it starts fresh.
            expect(h.messages(at: t0.addingTimeInterval(10 + ChatHistory.idleReset + 1)).isEmpty, "historyIdleReset")
            // Empty answers are not kept; New Chat clears.
            var e = ChatHistory()
            e.record(user: "hello", assistant: "  ", at: t0)
            expect(e.messages(at: t0).isEmpty, "historySkipsEmptyAnswer")
            e.record(user: "hello", assistant: "hi", at: t0)
            e.clear()
            expect(e.messages(at: t0).isEmpty, "historyClear")
        }

        Harness.run("ChatRequest") {
            let r = ChatRequest(model: "qwen3-vl:4b-instruct", messages: [ChatMessage(role: "user", content: "x")])
            let json = String(decoding: try JSONEncoder().encode(r), as: UTF8.self)
            expect(json.contains("\"keep_alive\":\"30m\""), "requestJSON keep_alive")
            expect(json.contains("\"num_ctx\":8192"), "requestJSON num_ctx")
            expect(json.contains("\"stream\":true"), "requestJSON stream")
        }

        Harness.run("OllamaClient") {
            let client = OllamaClient(session: StubURLProtocol.session())

            StubURLProtocol.behavior = .chunks([
                "{\"message\":{\"role\":\"assistant\",\"content\":\"Hel\"},\"done\":false}\n",
                "{\"message\":{\"role\":\"assistant\",\"content\":\"lo\"},\"done\":false}\n",
                "{\"message\":{\"role\":\"assistant\",\"content\":\"\"},\"done\":true,\"eval_count\":2}\n",
            ])
            let ok = try collect(client)
            expectEqual(ok.text, "Hello", "stubStream text")
            expectEqual(ok.last?.eval_count, 2, "stubStream eval_count")
            expect(ok.error == nil, "stubStream no error")

            StubURLProtocol.behavior = .fail(.cannotConnectToHost)
            expectEqual(try collect(client).error as? OllamaError, .notRunning, "stubNotRunning")

            StubURLProtocol.behavior = .chunks(
                ["{\"message\":{\"role\":\"assistant\",\"content\":\"Hel\"},\"done\":false}\n"],
                thenError: .networkConnectionLost)
            let dropped = try collect(client)
            expectEqual(dropped.error as? OllamaError, .interrupted, "stubDropsMidStream")
            expectEqual(dropped.text, "Hel", "stubDropsMidStream kept text")

            StubURLProtocol.behavior = .chunks(["{\"error\":\"model 'm' not found\"}"], status: 404)
            expectEqual(try collect(client).error as? OllamaError, .modelMissing("m"), "stubModelMissing")

            StubURLProtocol.behavior = .chunks(["{\"error\":\"out of memory\",\"done\":true}\n"])
            expectEqual(try collect(client).error as? OllamaError, .server("out of memory"), "stubServerError")

            StubURLProtocol.requestCount = 0
            let remote = OllamaClient(baseURL: URL(string: "https://example.com")!, session: StubURLProtocol.session())
            expectEqual(try collect(remote).error as? OllamaError, .blockedHost("example.com"), "blockedHostThrows")
            expectEqual(StubURLProtocol.requestCount, 0, "blockedHostSendsNothing")
        }
    }
}

enum RepetitionChecks {
    static func run() {
        Harness.run("RepetitionGuard") {
            // The user's real case (12/12): the model went round in circles for 30 s.
            let loop = (["tomu", "tumbuh", "kaki", "tangan", "wajah", "hati", "jiwa", "nafas", "suara", "cinta", "mata", "rasa"])
                .map { "satu \($0) satu raba" }.joined(separator: "\n")
            expect(RepetitionGuard.isLooping(loop), "repeatCatchesSatuRaba")
            expect(RepetitionGuard.isLooping(String(repeating: "Ha! ", count: 45)), "repeatCatchesSameWord")
            expect(RepetitionGuard.isLooping(String(repeating: "はい、", count: 30)), "repeatCatchesJapanese")
            expect(RepetitionGuard.isLooping("Okay.\nOkay.\nOkay.\nOkay."), "repeatCatchesSameShortLine")

            // Normal answers must never be cut.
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
                // Check every prefix, as the guard runs on each streamed piece.
                var cut = false
                for end in text.indices where RepetitionGuard.isLooping(String(text[..<end])) { cut = true; break }
                expect(!cut, "repeatKeepsNormal\(name)")
            }
        }
    }
}
