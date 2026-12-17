import Foundation
import PipCore

/// Streams answers, native Function Calling events, and Neural TTS audio from Gemini.
/// API keys are transmitted strictly in `x-goog-api-key` headers, redirects are refused, and nothing logs keys.
/// `@unchecked Sendable`: all stored properties are immutable `let` constants / `@Sendable` closures.
public final class GeminiClient: NeuralTTSStreamingClient, @unchecked Sendable {
    private let model: String
    private let key: @Sendable () -> String?
    private let internetAllowed: @Sendable () -> Bool
    private let session: URLSession
    private let usageSink: (any GeminiUsageSink)?

    public init(model: String,
                key: @escaping @Sendable () -> String?,
                internetAllowed: @escaping @Sendable () -> Bool,
                session: URLSession = .shared,
                usageSink: (any GeminiUsageSink)? = nil) {
        self.usageSink = usageSink
        self.model = model
        self.key = key
        self.internetAllowed = internetAllowed
        self.session = session
    }

    /// Builds a validated POST request for `:streamGenerateContent?alt=sse`. Never force-unwraps invalid model names.
    public static func makeRequest(model: String, key: String, body: Data) -> URLRequest {
        let safeModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? PipSettings.defaultGeminiModel
        let urlString = "https://\(NetworkPolicy.geminiHost)/v1beta/models/\(safeModel):streamGenerateContent?alt=sse"
        let url = URL(string: urlString) ?? URL(string: "https://\(NetworkPolicy.geminiHost)/v1beta/models/\(PipSettings.defaultGeminiModel):streamGenerateContent?alt=sse")!
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        r.httpBody = body
        r.timeoutInterval = 60
        return r
    }

    /// Builds a POST request for the Interactions API (used by Gemini 3.8 Flash-Lite Streaming Neural TTS).
    public static func makeInteractionsRequest(key: String, body: Data) -> URLRequest {
        let url = URL(string: "https://\(NetworkPolicy.geminiHost)/v1beta/interactions")!
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        r.httpBody = body
        r.timeoutInterval = 30
        return r
    }

    /// Refuses every redirect so the API key can never be forwarded to another host.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// Streams plain reply text chunk by chunk (backward-compatible classic path).
    public func stream(messages: [ChatMessage], thinking: ThinkingSetting?) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var gotText = false
                    for try await event in streamEvents(messages: messages, thinking: thinking,
                                                        functionDeclarations: nil, enableGoogleSearch: false,
                                                        maxOutputTokens: GeminiProtocol.outputCap) {
                        if case .text(let t) = event {
                            gotText = true
                            continuation.yield(t)
                        }
                    }
                    if gotText {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: GeminiError.failure(.noText))
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Streams text tokens AND native Function Calling events (`GeminiStreamEvent`).
    public func streamEvents(messages: [ChatMessage],
                             thinking: ThinkingSetting?,
                             functionDeclarations: [[String: Any]]? = nil,
                             enableGoogleSearch: Bool = false,
                             extraTurns: [[String: Any]] = [],
                             maxOutputTokens: Int = GeminiProtocol.toolOutputCap) -> AsyncThrowingStream<GeminiStreamEvent, Error> {
        // Pre-encode JSON synchronously outside the Task so non-Sendable `[String: Any]` never crosses actor boundaries.
        let encodedBodyResult: Result<Data, Error> = Result {
            try GeminiProtocol.bodyWithTools(
                messages: messages,
                thinking: thinking,
                functionDeclarations: functionDeclarations,
                enableGoogleSearch: enableGoogleSearch,
                extraTurns: extraTurns,
                maxOutputTokens: maxOutputTokens
            )
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard internetAllowed() else { throw GeminiError.blocked }
                    guard let apiKey = key(), !apiKey.isEmpty else { throw GeminiError.noKey }
                    let body = try encodedBodyResult.get()
                    let request = Self.makeRequest(model: model, key: apiKey, body: body)
                    guard let url = request.url,
                          NetworkPolicy.isAllowed(url, internetAllowed: true, enabledCapabilities: [.gemini]) else {
                        throw GeminiError.blocked
                    }

                    let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects())
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if status != 200 {
                        var errorBody = Data()
                        for try await b in bytes {
                            errorBody.append(b)
                            if errorBody.count >= 65_536 { break }
                        }
                        let failure = GeminiFailure.from(httpStatus: status,
                                                         errorStatus: GeminiProtocol.errorStatus(fromBody: errorBody))
                        if failure == .quota { usageSink?.quotaHit(model: model) }
                        throw GeminiError.failure(failure)
                    }

                    var gotAny = false
                    var lastUsage: GeminiUsage?
                    defer { if gotAny { usageSink?.record(model: model, usage: lastUsage) } }
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        var payload = line.dropFirst(5)
                        if payload.first == " " { payload = payload.dropFirst() }
                        guard !payload.isEmpty else { continue }
                        if let u = GeminiProtocol.usage(fromEvent: Data(payload.utf8)) { lastUsage = u }
                        let events = GeminiProtocol.events(fromEvent: Data(payload.utf8))
                        for ev in events {
                            gotAny = true
                            continuation.yield(ev)
                        }
                    }
                    if gotAny {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: GeminiError.failure(.noText))
                    }
                } catch let e as URLError {
                    switch e.code {
                    case .cancelled: continuation.finish(throwing: CancellationError())
                    case .timedOut: continuation.finish(throwing: GeminiError.failure(.timeout))
                    default: continuation.finish(throwing: GeminiError.failure(.other("network:\(e.code.rawValue)")))
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Streams raw 24 kHz mono L16 PCM audio chunks from Gemini 3.8 Flash-Lite Neural TTS (`/v1beta/interactions`).
    public func streamNeuralTTS(text: String,
                                voice: String = PipSettings.defaultGeminiVoice,
                                style: String? = "natural, clear, and concise",
                                ttsModel: String = PipSettings.defaultGeminiTTSModel) -> AsyncThrowingStream<Data, Error> {
        let encodedBodyResult: Result<Data, Error> = Result {
            try GeminiTTSProtocol.requestBody(text: text, voice: voice, style: style, model: ttsModel)
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard internetAllowed() else { throw GeminiError.blocked }
                    guard let apiKey = key(), !apiKey.isEmpty else { throw GeminiError.noKey }
                    let body = try encodedBodyResult.get()
                    let request = Self.makeInteractionsRequest(key: apiKey, body: body)
                    guard let url = request.url,
                          NetworkPolicy.isAllowed(url, internetAllowed: true, enabledCapabilities: [.gemini]) else {
                        throw GeminiError.blocked
                    }
                    let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects())
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if status != 200 {
                        var errorBody = Data()
                        for try await b in bytes {
                            errorBody.append(b)
                            if errorBody.count >= 65_536 { break }
                        }
                        throw GeminiError.failure(.from(httpStatus: status,
                                                        errorStatus: GeminiProtocol.errorStatus(fromBody: errorBody)))
                    }
                    var gotAudio = false
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        var payload = line.dropFirst(5)
                        if payload.first == " " { payload = payload.dropFirst() }
                        guard !payload.isEmpty else { continue }
                        if let pcm = GeminiTTSProtocol.audioChunk(fromEvent: Data(payload.utf8)) {
                            gotAudio = true
                            continuation.yield(pcm)
                        }
                    }
                    if gotAudio {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: GeminiError.failure(.noText))
                    }
                } catch let e as URLError {
                    switch e.code {
                    case .cancelled: continuation.finish(throwing: CancellationError())
                    case .timedOut: continuation.finish(throwing: GeminiError.failure(.timeout))
                    default: continuation.finish(throwing: GeminiError.failure(.other("network:\(e.code.rawValue)")))
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
