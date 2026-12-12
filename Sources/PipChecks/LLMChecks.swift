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
