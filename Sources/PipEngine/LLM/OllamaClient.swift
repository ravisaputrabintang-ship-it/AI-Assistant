import Foundation
import PipCore

/// Talks to the local Ollama server. Every URL passes LocalOnly before anything is sent.
public final class OllamaClient: @unchecked Sendable {
    public let baseURL: URL
    private let session: URLSession

    public init(baseURL: URL = URL(string: "http://127.0.0.1:11434")!, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    private func url(_ path: String) throws -> URL {
        let u = path.isEmpty ? baseURL : baseURL.appendingPathComponent(path)
        guard LocalOnly.isAllowed(u) else { throw OllamaError.blockedHost(u.host(percentEncoded: false) ?? u.absoluteString) }
        return u
    }

    /// GET / answers "Ollama is running" when the server is up.
    public func isRunning() async -> Bool {
        guard let u = try? url("") else { return false }
        var r = URLRequest(url: u)
        r.timeoutInterval = 2
        guard let (data, _) = try? await session.data(for: r) else { return false }
        return String(decoding: data, as: UTF8.self).contains("Ollama is running")
    }

    public func installedModels() async throws -> [String] {
        struct Tags: Decodable { struct M: Decodable { let name: String }; let models: [M] }
        do {
            let (data, _) = try await session.data(from: try url("api/tags"))
            return try JSONDecoder().decode(Tags.self, from: data).models.map(\.name)
        } catch let e as URLError where e.code == .cannotConnectToHost {
            throw OllamaError.notRunning
        }
    }

    /// Drops `model` from Ollama's memory now (see `ChatRequest.unload`).
    public func unload(model: String) async throws {
        for try await _ in chat(.unload(model: model)) {}
    }

    /// Streams the reply chunk by chunk.
    public func chat(_ request: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var gotChunk = false
                do {
                    var r = URLRequest(url: try url("api/chat"))
                    r.httpMethod = "POST"
                    r.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    r.httpBody = try JSONEncoder().encode(request)
                    r.timeoutInterval = 300

                    let (bytes, response) = try await session.bytes(for: r)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if status != 200 {
                        var body = Data()
                        for try await b in bytes { body.append(b) }
                        let text = String(decoding: body, as: UTF8.self)
                        if status == 404 && text.contains("not found") { throw OllamaError.modelMissing(request.model) }
                        throw OllamaError.http(status, text)
                    }

                    var buffer = NDJSONLineBuffer()
                    var pending = Data()
                    func emit(_ lines: [Data]) throws {
                        for line in lines {
                            let chunk = try JSONDecoder().decode(ChatChunk.self, from: line)
                            if let e = chunk.error { throw OllamaError.server(e) }
                            gotChunk = true
                            continuation.yield(chunk)
                        }
                    }
                    for try await b in bytes {
                        pending.append(b)
                        if b == 0x0A {
                            try emit(buffer.append(pending))
                            pending.removeAll(keepingCapacity: true)
                        }
                    }
                    try emit(buffer.append(pending))
                    if let last = buffer.flush() { try emit([last]) }
                    continuation.finish()
                } catch let e as URLError {
                    if e.code == .cancelled {
                        continuation.finish(throwing: CancellationError())
                    } else if gotChunk {
                        continuation.finish(throwing: OllamaError.interrupted)
                    } else if e.code == .cannotConnectToHost || e.code == .networkConnectionLost {
                        continuation.finish(throwing: OllamaError.notRunning)
                    } else {
                        continuation.finish(throwing: e)
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
