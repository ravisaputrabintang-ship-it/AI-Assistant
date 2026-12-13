import Foundation
import PipCore
import PipEngine

enum BrainChecks {
    static func run() {
        Harness.run("BrainChooser") {
            let t0 = Date(timeIntervalSince1970: 1_000_000)

            // Choice order: internet off, then no key, then network down, then back-off.
            let fresh = BrainChooser()
            expectEqual(fresh.choose(internetAllowed: false, hasKey: true, networkUp: true, now: t0),
                        .local(reason: "internet-off"), "brainInternetOff")
            expectEqual(fresh.choose(internetAllowed: true, hasKey: false, networkUp: true, now: t0),
                        .local(reason: "no-key"), "brainNoKey")
            expectEqual(fresh.choose(internetAllowed: true, hasKey: true, networkUp: false, now: t0),
                        .local(reason: "offline"), "brainOffline")
            expectEqual(fresh.choose(internetAllowed: false, hasKey: false, networkUp: false, now: t0),
                        .local(reason: "internet-off"), "brainInternetOffWins")
            expectEqual(fresh.choose(internetAllowed: true, hasKey: true, networkUp: true, now: t0),
                        .online, "brainOnline")

            // Quota errors back off 900 s.
            var quota = BrainChooser()
            quota.recordFailure(.quota, at: t0)
            expectEqual(quota.lastFailure, .quota, "lastFailureRecorded")
            expectEqual(quota.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                     now: t0.addingTimeInterval(899)),
                        .local(reason: "backoff"), "quotaBacksOff15Min")
            expectEqual(quota.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                     now: t0.addingTimeInterval(901)),
                        .online, "quotaBackoffEnds")

            // Timeouts back off 60 s.
            var timeout = BrainChooser()
            timeout.recordFailure(.timeout, at: t0)
            expectEqual(timeout.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                       now: t0.addingTimeInterval(59)),
                        .local(reason: "backoff"), "timeoutBacksOffOneMinute")
            expectEqual(timeout.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                       now: t0.addingTimeInterval(61)),
                        .online, "timeoutBackoffEnds")

            // A rejected key backs off 60 s, like other errors.
            var rejected = BrainChooser()
            rejected.recordFailure(.keyRejected, at: t0)
            expectEqual(rejected.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                        now: t0.addingTimeInterval(59)),
                        .local(reason: "backoff"), "keyRejectedBacksOffOneMinute")
            expectEqual(rejected.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                        now: t0.addingTimeInterval(61)),
                        .online, "keyRejectedBackoffEnds")

            // A later failure never shortens a back-off already running, but can lengthen it.
            var stacked = BrainChooser()
            stacked.recordFailure(.quota, at: t0)
            stacked.recordFailure(.other("http-500"), at: t0.addingTimeInterval(10))
            expectEqual(stacked.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                       now: t0.addingTimeInterval(899)),
                        .local(reason: "backoff"), "otherFailureDoesNotShortenQuotaBackoff")
            var extended = BrainChooser()
            extended.recordFailure(.timeout, at: t0)
            extended.recordFailure(.quota, at: t0.addingTimeInterval(10))
            expectEqual(extended.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                        now: t0.addingTimeInterval(899)),
                        .local(reason: "backoff"), "laterFailureExtendsBackoff")

            // Success clears the last failure but does not shorten an active back-off.
            var recovered = BrainChooser()
            recovered.recordFailure(.quota, at: t0)
            recovered.recordSuccess()
            expectEqual(recovered.lastFailure, nil, "successClearsLastFailure")
            expectEqual(recovered.choose(internetAllowed: true, hasKey: true, networkUp: true,
                                         now: t0.addingTimeInterval(10)),
                        .local(reason: "backoff"), "successKeepsActiveBackoff")

            // Failure reasons as logged.
            expectEqual(GeminiFailure.quota.logReason, "http-429", "logReasonQuota")
            expectEqual(GeminiFailure.keyRejected.logReason, "key-rejected", "logReasonKeyRejected")
            expectEqual(GeminiFailure.timeout.logReason, "timeout", "logReasonTimeout")
            expectEqual(GeminiFailure.noText.logReason, "no-text", "logReasonNoText")
            expectEqual(GeminiFailure.other("http-500").logReason, "error:http-500", "logReasonOther")

            // HTTP status and error status mapping. Quota is checked first.
            expectEqual(GeminiFailure.from(httpStatus: 429, errorStatus: nil), .quota, "failure429")
            expectEqual(GeminiFailure.from(httpStatus: 400, errorStatus: "RESOURCE_EXHAUSTED"), .quota,
                        "failureExhausted")
            expectEqual(GeminiFailure.from(httpStatus: 403, errorStatus: "RESOURCE_EXHAUSTED"), .quota,
                        "quotaBeforeKeyRejected")
            expectEqual(GeminiFailure.from(httpStatus: 400, errorStatus: "API_KEY_INVALID"), .keyRejected,
                        "failureApiKeyInvalid")
            expectEqual(GeminiFailure.from(httpStatus: 401, errorStatus: nil), .keyRejected, "failure401")
            expectEqual(GeminiFailure.from(httpStatus: 403, errorStatus: "PERMISSION_DENIED"), .keyRejected,
                        "keyRejectedReason")
            expectEqual(GeminiFailure.from(httpStatus: 500, errorStatus: "INTERNAL"), .other("http-500"),
                        "failureOther")
            expectEqual(GeminiFailure.from(httpStatus: 400, errorStatus: "INVALID_ARGUMENT"), .other("http-400"),
                        "failureOtherBadRequest")
        }

        Harness.run("LocalModelKeeper") {
            // Online: the local model is unloaded once; offline: loaded once. No repeat requests.
            var k = LocalModelKeeper()
            expectEqual(k.update(for: .online), .unload, "keeperUnloadsWhenOnline")
            expectEqual(k.update(for: .online), nil, "keeperUnloadsOnce")
            expectEqual(k.update(for: .local(reason: "internet-off")), .load, "keeperLoadsWhenOffline")
            expectEqual(k.update(for: .local(reason: "network-down")), nil, "keeperLoadsOnce")
            expectEqual(k.update(for: .online), .unload, "keeperUnloadsAgain")
            // A failed request leaves the state unknown, so the next update tries again.
            k.markUnknown()
            expectEqual(k.update(for: .online), .unload, "keeperRetriesAfterFailure")
        }

        Harness.run("OllamaUnload") {
            // Ollama unloads a model on a chat request with no messages and keep_alive 0 (tried 2026-12-13:
            // done_reason "unload", llama-server gone, ~2.7 GB freed).
            let data = try! JSONEncoder().encode(ChatRequest.unload(model: "qwen3-vl:2b-instruct"))
            let json = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
            expectEqual(json["model"] as? String, "qwen3-vl:2b-instruct", "unloadModel")
            expectEqual((json["messages"] as? [Any])?.count, 0, "unloadNoMessages")
            expectEqual(json["keep_alive"] as? String, "0s", "unloadKeepAliveZero")
        }

        Harness.run("ScreenRouterVia") {
            // Online, the yes/no question goes to Gemini (the local model is unloaded); same rules otherwise.
            let asked = try! runBlocking {
                await ScreenRouterClient.needsScreen(question: "What does this mean?", via: "gemini") { _ in "Yes." }
            }
            expectEqual(asked.0, true, "routerViaAnswerYes")
            expectEqual(asked.1, "gemini", "routerViaLabel")
            let no = try! runBlocking {
                await ScreenRouterClient.needsScreen(question: "Is this a good idea?", via: "gemini") { _ in "no" }
            }
            expectEqual(no.0, false, "routerViaAnswerNo")
            let keyword = try! runBlocking {
                await ScreenRouterClient.needsScreen(question: "What's on my screen?", via: "gemini") { _ in
                    throw GeminiError.noKey   // must not be asked
                }
            }
            expectEqual(keyword.1, "keyword", "routerViaKeywordSkipsAsk")
            let failed = try! runBlocking {
                await ScreenRouterClient.needsScreen(question: "What does this mean?", via: "gemini") { _ in
                    throw GeminiError.failure(.timeout)
                }
            }
            expectEqual(failed.0, true, "routerViaFailedSendsScreen")
            expectEqual(failed.1, "gemini-failed", "routerViaFailedLabel")
            let doIt = try! runBlocking {
                await ScreenRouterClient.needsScreen(question: "fill this sheet with a budget", via: "gemini", doRequests: true) { _ in
                    throw GeminiError.noKey   // must not be asked
                }
            }
            expectEqual(doIt.0, true, "routerViaDoRequestNeedsScreen")
            expectEqual(doIt.1, "do-request", "routerViaDoRequestLabel")
            let local = try! runBlocking {
                await ScreenRouterClient.needsScreen(question: "fill this sheet with a budget", via: "model") { _ in "no" }
            }
            expect(local.1 != "do-request", "routerLocalNeverDoRequest")
        }

        Harness.run("AnswerFallback") {
            // Gemini failed before any text: this question is answered locally, and the reason is kept.
            expectEqual(FallbackRule.shouldFallBack(error: GeminiError.failure(.quota), gotText: false), .quota, "fallbackOnQuota")
            expectEqual(FallbackRule.shouldFallBack(error: GeminiError.failure(.noText), gotText: false), .noText, "fallbackOnNoText")
            expectEqual(FallbackRule.shouldFallBack(error: GeminiError.failure(.timeout), gotText: false), .timeout,
                        "fallbackOnTimeout")
            expectEqual(FallbackRule.shouldFallBack(error: GeminiError.failure(.keyRejected), gotText: false), .keyRejected,
                        "fallbackOnKeyRejected")
            // A stream that ends with neither text nor an error gave no answer either.
            expectEqual(FallbackRule.shouldFallBack(error: nil, gotText: false), .noText, "fallbackWhenStreamEndsEmpty")

            // Some text was already shown and spoken: keep it, don't start again locally.
            expectEqual(FallbackRule.shouldFallBack(error: GeminiError.failure(.other("network:-1009")), gotText: true), nil, "fallbackAfterTextDoesNotRestart")
            expectEqual(FallbackRule.shouldFallBack(error: nil, gotText: true), nil, "noFallbackOnSuccess")
            expect(FallbackRule.shouldFallBack(error: CancellationError(), gotText: false) == nil, "noFallbackOnUserCancel")

            // Refused before sending (only in a race after choose said online), or an error from elsewhere:
            // still answered locally, never silence.
            expectEqual(FallbackRule.shouldFallBack(error: GeminiError.blocked, gotText: false), .other("blocked"),
                        "fallbackOnBlockedRace")
            expectEqual(FallbackRule.shouldFallBack(error: GeminiError.noKey, gotText: false), .other("no-key"),
                        "fallbackOnNoKeyRace")
            expectEqual(FallbackRule.shouldFallBack(error: URLError(.badServerResponse), gotText: false), .other("unknown"),
                        "fallbackOnUnknownError")

            // The reason logged when an online answer is cut off after some text.
            expectEqual(FallbackRule.failure(for: GeminiError.failure(.other("network:-1009")))?.logReason,
                        "error:network:-1009", "interruptedReason")
        }

        Harness.run("OnlineRetry") {
            expectEqual(FallbackRule.maxOnlineAttempts, 2, "maxOnlineAttempts")
            for f in [GeminiFailure.timeout, .noText, .other("http-500"), .other("network:-1009"), .other("unknown")] {
                expect(f.isTransient, "transient \(f.logReason)")
            }
            for f in [GeminiFailure.quota, .keyRejected, .other("blocked"), .other("no-key")] {
                expect(!f.isTransient, "notTransient \(f.logReason)")
            }
            let table: [(GeminiFailure, Int, Bool, OnlineFailureAction)] = [
                (.timeout, 1, true, .retry),
                (.timeout, 2, true, .giveUp),
                (.noText, 1, true, .retry),
                (.other("http-503"), 2, true, .giveUp),
                (.timeout, 1, false, .local(backoff: false)),
                (.timeout, 2, false, .local(backoff: false)),
                (.quota, 1, true, .local(backoff: true)),
                (.keyRejected, 1, true, .local(backoff: true)),
                (.other("blocked"), 1, false, .local(backoff: true)),
            ]
            for (f, attempt, online, want) in table {
                expectEqual(FallbackRule.afterFailure(f, attempt: attempt, stillOnline: online), want,
                            "afterFailure \(f.logReason) #\(attempt) online=\(online)")
            }
        }

        Harness.run("GeminiProtocol") {
            let msgs = [ChatMessage(role: "system", content: "SYS"),
                        ChatMessage(role: "user", content: "q1"), ChatMessage(role: "assistant", content: "a1"),
                        ChatMessage(role: "user", content: "q2", images: ["QUJD"])]
            let json = try JSONSerialization.jsonObject(with: try GeminiProtocol.body(messages: msgs, thinking: nil)) as! [String: Any]
            let sys = (json["systemInstruction"] as! [String: Any])["parts"] as! [[String: Any]]
            expectEqual(sys.first?["text"] as? String, "SYS", "geminiSystemInstruction")
            let contents = json["contents"] as! [[String: Any]]
            expectEqual(contents.map { $0["role"] as! String }, ["user", "model", "user"], "geminiRoles")
            let lastParts = contents[2]["parts"] as! [[String: Any]]
            expectEqual((lastParts[0]["inlineData"] as? [String: String])?["mimeType"], "image/jpeg", "geminiImageFirst")
            expectEqual(lastParts[1]["text"] as? String, "q2", "geminiTextAfterImage")
            expectEqual((json["generationConfig"] as! [String: Any])["maxOutputTokens"] as? Int, 1024, "geminiOutputCap")
            expect((json["generationConfig"] as! [String: Any])["temperature"] == nil, "geminiNoTemperature")
            let withThinking = try JSONSerialization.jsonObject(with: try GeminiProtocol.body(messages: msgs,
                thinking: ThinkingSetting(fieldPath: ["thinkingConfig", "thinkingLevel"], value: "low"))) as! [String: Any]
            expectEqual(((withThinking["generationConfig"] as! [String: Any])["thinkingConfig"] as? [String: String])?["thinkingLevel"], "low", "geminiThinkingPath")

            var sse = SSELineBuffer()
            let lines = sse.append(Data("data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Hel\"}]}}]}\n\n: ping\n\ndata: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"lo\"}]}}]}\n".utf8))
            expectEqual(lines.compactMap(GeminiProtocol.text(fromEvent:)), ["Hel", "lo"], "sseTwoEvents")
            expectEqual(GeminiProtocol.text(fromEvent: Data("{\"candidates\":[{\"finishReason\":\"SAFETY\"}]}".utf8)), nil, "sseNoTextIsEmpty")
            expectEqual(GeminiProtocol.errorStatus(fromBody: Data("{\"error\":{\"code\":429,\"status\":\"RESOURCE_EXHAUSTED\"}}".utf8)), "RESOURCE_EXHAUSTED", "geminiErrorStatus")
            var split = SSELineBuffer()
            expectEqual(split.append(Data("data: {\"a\"".utf8)).count, 0, "sseWaitsForLineEnd")
            expectEqual(split.append(Data(":1}\n".utf8)).count, 1, "sseJoinsSplitLine")
            var crlf = SSELineBuffer()
            expectEqual(crlf.append(Data("data: {\"b\":2}\r\n\r\n".utf8)).map { String(decoding: $0, as: UTF8.self) }, ["{\"b\":2}"], "sseCRLF")
            var tail = SSELineBuffer()
            expectEqual(tail.append(Data("data: {\"c\":3}".utf8)).count, 0, "sseUnterminatedWaits")
            expectEqual(tail.flush().map { String(decoding: $0, as: UTF8.self) }, "{\"c\":3}", "sseFlushLastLine")
            expectEqual(tail.flush(), nil, "sseFlushClears")
        }

        Harness.run("GeminiClient") {
            let r = GeminiClient.makeRequest(model: "gemini-3.8-flash", key: "TESTKEY", body: Data("{}".utf8))
            expectEqual(r.url?.host(), NetworkPolicy.geminiHost, "clientHost")
            expect(r.url?.absoluteString.contains("TESTKEY") == false, "clientKeyNotInURL")
            expectEqual(r.value(forHTTPHeaderField: "x-goog-api-key"), "TESTKEY", "clientKeyHeader")
            expectEqual(r.httpMethod, "POST", "clientPost")
            expect(r.url?.path().hasSuffix(":streamGenerateContent") == true, "clientStreamPath")
            expectEqual(r.url?.query(), "alt=sse", "clientSSEQuery")
            expectEqual(r.timeoutInterval, 60, "clientTimeout")
            expect(r.url.map { NetworkPolicy.isAllowed($0, internetAllowed: true) } == true, "clientURLAllowedWhenOn")

            // No network is touched by either check below: both fail before a request is built.
            let off = GeminiClient(model: "m", key: { "K" }, internetAllowed: { false })
            let offError: GeminiError? = try runBlocking {
                do { for try await _ in off.stream(messages: [], thinking: nil) {} } catch let e as GeminiError { return e }
                return nil
            }
            expectEqual(offError, .blocked, "clientBlockedWhenOff")

            let noKey = GeminiClient(model: "m", key: { nil }, internetAllowed: { true })
            let noKeyError: GeminiError? = try runBlocking {
                do { for try await _ in noKey.stream(messages: [], thinking: nil) {} } catch let e as GeminiError { return e }
                return nil
            }
            expectEqual(noKeyError, .noKey, "clientNoKey")
        }

        Harness.run("GeminiKeyStore") {
            let store = GeminiKeyStore(service: "local.pip.PipChecks.test")
            try? store.remove()
            defer { try? store.remove() }
            expect(!store.hasKey, "keyStoreEmpty")
            try store.save("abc123")
            expectEqual(store.load(), "abc123", "keyStoreRoundTrip")
            expect(store.hasKey, "keyStoreHasKey")
            try store.save("def456")
            expectEqual(store.load(), "def456", "keyStoreReplaces")
            try store.remove()
            expect(store.load() == nil, "keyStoreRemoved")
            try store.remove()
            expect(!store.hasKey, "keyStoreRemoveTwiceOK")
        }
    }
}
