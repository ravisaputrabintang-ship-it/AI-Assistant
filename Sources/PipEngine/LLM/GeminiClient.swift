import Foundation
import PipCore

/// Streams answers from Gemini. The key goes only in the `x-goog-api-key` header; nothing here logs it.
public final class GeminiClient: @unchecked Sendable {
    private let model: String
    private let key: @Sendable () -> String?
    private let internetAllowed: @Sendable () -> Bool
    private let session: URLSession

    public init(model: String,
                key: @escaping @Sendable () -> String?,
                internetAllowed: @escaping @Sendable () -> Bool,
                session: URLSession = .shared) {
        self.model = model
        self.key = key
        self.internetAllowed = internetAllowed
        self.session = session
    }

    public static func makeRequest(model: String, key: String, body: Data) -> URLRequest {
        var r = URLRequest(url: URL(string: "https://\(NetworkPolicy.geminiHost)/v1beta/models/\(model):streamGenerateContent?alt=sse")!)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        r.httpBody = body
        r.timeoutInterval = 60
        return r
    }

    /// Refuses every redirect, so the key can never be sent to another host.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// Streams the reply text chunk by chunk. Throws `GeminiError`, or `CancellationError` when cancelled.
    public func stream(messages: [ChatMessage], thinking: ThinkingSetting?) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard internetAllowed() else { throw GeminiError.blocked }
                    guard let apiKey = key(), !apiKey.isEmpty else { throw GeminiError.noKey }
                    let body = try GeminiProtocol.body(messages: messages, thinking: thinking)
                    let request = Self.makeRequest(model: model, key: apiKey, body: body)
                    guard let url = request.url, NetworkPolicy.isAllowed(url, internetAllowed: true) else {
                        throw GeminiError.blocked
                    }

                    let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects())
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if status != 200 {
                        var errorBody = Data()
                        for try await b in bytes { errorBody.append(b) }
                        throw GeminiError.failure(.from(httpStatus: status,
                                                        errorStatus: GeminiProtocol.errorStatus(fromBody: errorBody)))
                    }

                    var gotText = false
                    var buffer = SSELineBuffer()
                    func emit(_ payloads: [Data]) {
                        for p in payloads {
                            if let text = GeminiProtocol.text(fromEvent: p) {
                                gotText = true
                                continuation.yield(text)
                            }
                        }
                    }
                    var pending = Data()
                    for try await b in bytes {
                        pending.append(b)
                        if b == 0x0A {
                            emit(buffer.append(pending))
                            pending.removeAll(keepingCapacity: true)
                        }
                    }
                    emit(buffer.append(pending))
                    if let last = buffer.flush() { emit([last]) }
                    if gotText {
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
