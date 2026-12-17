import AppKit
import PipCore
import PipEngine

/// Manual tool: `open -n build/Pip.app --args --gemini-selftest [--gemini-model <name>]`.
/// Sends a few real requests with the saved key, logs the outcome of each (lines start with "selftest"),
/// then quits. Never logs the key, headers or request bodies.
@MainActor
enum GeminiSelfTest {
    /// Candidate thinking setting for part (d). Change here after the first run.
    static let candidateThinking = ThinkingSetting(fieldPath: ["thinkingConfig", "thinkingLevel"], value: "low")

    nonisolated static let requestTimeout: TimeInterval = 45

    static func run(settings: PipSettings, keyStore: GeminiKeyStore) async {
        let args = CommandLine.arguments
        var model = settings.geminiModel
        if let i = args.firstIndex(of: "--gemini-model"), i + 1 < args.count { model = args[i + 1] }

        guard settings.allowInternet, let key = keyStore.load() else {
            PipLog.info("selftest: needs Allow Internet on and a saved key")
            return
        }
        PipLog.info("selftest start model=\(model) candidateThinking=\(candidateThinking.fieldPath.joined(separator: "."))=\(candidateThinking.value)")

        let allowed = settings.allowInternet
        let client = GeminiClient(model: model, key: { key }, internetAllowed: { allowed })

        // (a) text, plus one raw look at the first event.
        await rawProbe(label: "selftest a raw", model: model, key: key, allowInternet: settings.allowInternet, text: "Reply with the word ok.")
        await ask("selftest a", client, [ChatMessage(role: "user", content: "Reply with the word ok.")], nil)

        // (b) Pip's real system prompt, one prior exchange, Indonesian.
        let history = [ChatMessage(role: "user", content: "What's 2+2?"), ChatMessage(role: "assistant", content: "4.")]
        let b = PromptBuilder.messages(history: history, userText: "Siapa presiden pertama Indonesia?",
                                       languageName: "Indonesian", imageBase64: nil, placement: .system)
        await ask("selftest b", client, b, nil)

        // (c) synthetic image.
        if let jpeg = syntheticJPEG() {
            PipLog.info("selftest c image bytes=\(jpeg.count)")
            let msg = ChatMessage(role: "user", content: "What text is in this image? Answer with the text only.",
                                  images: [jpeg.base64EncodedString()])
            await ask("selftest c", client, [msg], nil)
        } else {
            PipLog.info("selftest c: could not render test image")
        }

        // (d) thinking comparison.
        let questions = ["How do I split a clip in CapCut?",
                         "Di DaVinci Resolve, bagaimana cara menambahkan teks?",
                         "Premiere Proでクリップを速くするには?"]
        for (i, q) in questions.enumerated() {
            let msgs = [ChatMessage(role: "user", content: q)]
            await ask("selftest d\(i + 1) default", client, msgs, nil)
            await ask("selftest d\(i + 1) candidate", client, msgs, candidateThinking)
        }
        await toolRoundTrip(client)
        PipLog.info("selftest done")
    }

    // MARK: Tool round trip

    /// (e) asks for a tool call, then answers it with a made-up result. Nothing is executed.
    private static func toolRoundTrip(_ client: GeminiClient) async {
        await pace()
        let line = await withLimit { () -> String in
            let ask = [ChatMessage(role: "user", content: "What is the weather in Tokyo? Use the get_weather tool.")]
            let tools = ToolRegistry.geminiFunctionDeclarations(weatherEnabled: true, screenControlEnabled: false)
            var calls: [ToolCall] = []
            var step = "call"
            do {
                for try await event in client.streamEvents(messages: ask, thinking: nil, functionDeclarations: tools) {
                    if case .functionCall(let call) = event { calls.append(call) }
                }
                step = "follow_up"
                let results = calls.map {
                    ToolExecutionResult(callID: $0.id, toolName: $0.name, succeeded: true, summary: "Tokyo: 12 C, clear")
                }
                var reply = ""
                for try await event in client.streamEvents(messages: ask, thinking: nil, functionDeclarations: tools,
                                                           extraTurns: GeminiProtocol.toolTurns(calls: calls, results: results)) {
                    if case .text(let text) = event { reply += text }
                }
                let signed = calls.filter { $0.thoughtSignature != nil }.count
                return "ok calls=\(calls.count) signed=\(signed) reply_chars=\(reply.count)"
            } catch {
                return "failed step=\(step) calls=\(calls.count) error=\(error)"
            }
        }
        PipLog.info("selftest e tool \(line ?? "timeout")")
    }

    // MARK: Requests

    private struct Outcome: Sendable {
        var result: String
        var firstMs: Int?
        var totalMs: Int
        var text: String
    }

    private static var sentAny = false

    /// Waits 4 s before every request except the first (free-tier per-minute limits).
    private static func pace() async {
        if sentAny { try? await Task.sleep(for: .seconds(4)) }
        sentAny = true
    }

    private static func ask(_ label: String, _ client: GeminiClient, _ messages: [ChatMessage],
                            _ thinking: ThinkingSetting?) async {
        await pace()
        let outcome = await withLimit {
            let start = ContinuousClock.now
            var text = ""
            var first: Int?
            var result = "ok"
            do {
                for try await chunk in client.stream(messages: messages, thinking: thinking) {
                    if first == nil { first = ms(ContinuousClock.now - start) }
                    text += chunk
                }
            } catch let e as GeminiError {
                switch e {
                case .blocked: result = "blocked"
                case .noKey: result = "noKey"
                case .failure(let f): result = f.logReason
                }
            } catch is CancellationError {
                result = "cancelled"
            } catch {
                result = "error"
            }
            return Outcome(result: result, firstMs: first, totalMs: ms(ContinuousClock.now - start), text: text)
        } ?? Outcome(result: "timeout", firstMs: nil, totalMs: Int(requestTimeout * 1000), text: "")
        PipLog.info("\(label) result=\(outcome.result) first_text=\(outcome.firstMs.map(String.init) ?? "-")ms "
                    + "total=\(outcome.totalMs)ms chars=\(outcome.text.count) text=\(clip(outcome.text))")
    }

    /// Request (a) only: HTTP status, top-level keys of the first SSE event, and its usageMetadata.
    private static func rawProbe(label: String, model: String, key: String, allowInternet: Bool, text: String) async {
        let body: Data
        do {
            body = try GeminiProtocol.body(messages: [ChatMessage(role: "user", content: text)], thinking: nil)
        } catch {
            PipLog.info("\(label): could not encode body")
            return
        }
        await pace()
        let request = GeminiClient.makeRequest(model: model, key: key, body: body)
        guard let url = request.url, NetworkPolicy.isAllowed(url, internetAllowed: allowInternet) else {
            PipLog.info("\(label): blocked by NetworkPolicy")
            return
        }
        let line: String? = await withLimit {
            do {
                let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
                defer { session.finishTasksAndInvalidate() }
                let (bytes, response) = try await session.bytes(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status != 200 {
                    var errBody = Data()
                    for try await b in bytes {
                        errBody.append(b)
                        if errBody.count >= 65_536 { break }
                    }
                    let st = GeminiProtocol.errorStatus(fromBody: errBody) ?? "-"
                    var msg = "-"
                    if let root = try? JSONSerialization.jsonObject(with: errBody) as? [String: Any],
                       let e = root["error"] as? [String: Any], let m = e["message"] as? String {
                        msg = clip(m)
                    }
                    return "http=\(status) error.status=\(st) error.message=\(msg)"
                }
                var buf = Data()
                var total = 0
                var first: Data?
                for try await b in bytes {
                    total += 1
                    if b == 0x0A {
                        if let s = String(data: buf, encoding: .utf8), s.hasPrefix("data:") {
                            first = Data(s.dropFirst(5).trimmingCharacters(in: .whitespaces).utf8)
                            break
                        }
                        buf.removeAll(keepingCapacity: true)
                    } else {
                        buf.append(b)
                    }
                    if total > 65_536 { break }
                }
                guard let first, let obj = try? JSONSerialization.jsonObject(with: first) as? [String: Any] else {
                    return "http=\(status) first event: none (non-SSE or error body)"
                }
                var s = "http=\(status) keys=\(obj.keys.sorted().joined(separator: ","))"
                if let u = obj["usageMetadata"],
                   let d = try? JSONSerialization.data(withJSONObject: u, options: [.sortedKeys]),
                   let t = String(data: d, encoding: .utf8) {
                    s += " usageMetadata=\(t)"
                } else {
                    s += " usageMetadata=none"
                }
                return s
            } catch {
                return "request failed: \((error as? URLError).map { "network:\($0.code.rawValue)" } ?? "error")"
            }
        }
        PipLog.info("\(label) \(line ?? "timeout")")
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // MARK: Helpers

    /// Runs `op`; returns nil (after cancelling it) if it takes longer than `requestTimeout`.
    nonisolated private static func withLimit<T: Sendable>(_ op: @escaping @Sendable () async -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await op() }
            group.addTask {
                try? await Task.sleep(for: .seconds(requestTimeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    nonisolated private static func ms(_ d: Duration) -> Int {
        let c = d.components
        return Int(c.seconds * 1000 + c.attoseconds / 1_000_000_000_000_000)
    }

    nonisolated private static func clip(_ s: String) -> String {
        let flat = s.replacingOccurrences(of: "\r\n", with: "⏎").replacingOccurrences(of: "\n", with: "⏎")
        return flat.count > 400 ? String(flat.prefix(400)) + "…" : flat
    }

    /// 640x360 JPEG, white background, large black "PIP TEST 42". Generated in code, nothing from the screen.
    private static func syntheticJPEG() -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 360,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 640, height: 360).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 96),
            .foregroundColor: NSColor.black,
        ]
        let str = NSAttributedString(string: "PIP TEST 42", attributes: attrs)
        let size = str.size()
        str.draw(at: NSPoint(x: (640 - size.width) / 2, y: (360 - size.height) / 2))
        ctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }
}
