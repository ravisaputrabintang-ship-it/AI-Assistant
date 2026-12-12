import Foundation

/// Where a thinking-effort value goes inside `generationConfig`, e.g. ["thinkingConfig", "thinkingLevel"].
public struct ThinkingSetting: Sendable {
    public var fieldPath: [String]
    public var value: String

    public init(fieldPath: [String], value: String) {
        self.fieldPath = fieldPath
        self.value = value
    }
}

/// Pure encoding and parsing for Gemini's streamGenerateContent API. No networking.
public enum GeminiProtocol {
    public static let outputCap = 1024

    /// No thinking field is sent, so the model default applies (minimal on flash-lite). Sending "minimal" would
    /// error on gemini-3.8-flash if the model setting is changed. Measured 12/12.
    public static let defaultThinking: ThinkingSetting? = nil

    /// Builds the JSON request body from Pip's chat messages.
    public static func body(messages: [ChatMessage], thinking: ThinkingSetting?) throws -> Data {
        var root: [String: Any] = [:]
        var contents: [[String: Any]] = []
        var sawSystem = false

        for m in messages {
            if m.role == "system" {
                if !sawSystem {
                    sawSystem = true
                    if !m.content.isEmpty { root["systemInstruction"] = ["parts": [["text": m.content]]] }
                }
                continue
            }
            var parts: [[String: Any]] = (m.images ?? []).map {
                ["inlineData": ["mimeType": "image/jpeg", "data": $0]]
            }
            if !m.content.isEmpty { parts.append(["text": m.content]) }
            if parts.isEmpty { continue }
            contents.append(["role": m.role == "assistant" ? "model" : "user", "parts": parts])
        }
        root["contents"] = contents

        var config: [String: Any] = ["maxOutputTokens": outputCap]
        if let t = thinking, let first = t.fieldPath.first {
            config[first] = nested(Array(t.fieldPath.dropFirst()), t.value)
        }
        root["generationConfig"] = config
        return try JSONSerialization.data(withJSONObject: root)
    }

    private static func nested(_ path: [String], _ value: String) -> Any {
        guard let first = path.first else { return value }
        return [first: nested(Array(path.dropFirst()), value)]
    }

    /// The text of `candidates[0].content.parts[]` joined; nil when there is none.
    public static func text(fromEvent json: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else { return nil }
        let joined = parts.compactMap { $0["text"] as? String }.joined()
        return joined.isEmpty ? nil : joined
    }

    /// `error.status` from an error response body, e.g. "RESOURCE_EXHAUSTED".
    public static func errorStatus(fromBody body: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = root["error"] as? [String: Any] else { return nil }
        return error["status"] as? String
    }
}

/// Splits a server-sent-events byte stream into `data:` payloads, however the bytes arrive.
public struct SSELineBuffer: Sendable {
    private var pending = Data()

    public init() {}

    /// Returns the payload (without "data:" and one optional space) of every complete data line now available.
    public mutating func append(_ d: Data) -> [Data] {
        pending.append(d)
        var payloads: [Data] = []
        while let nl = pending.firstIndex(of: 0x0A) {
            var line = pending[pending.startIndex..<nl]
            if line.last == 0x0D { line = line.dropLast() }
            let prefix = Data("data:".utf8)
            if line.starts(with: prefix) {
                var payload = line.dropFirst(prefix.count)
                if payload.first == 0x20 { payload = payload.dropFirst() }
                if !payload.isEmpty { payloads.append(Data(payload)) }
            }
            pending = Data(pending[pending.index(after: nl)...])
        }
        return payloads
    }

    /// Call when the byte stream ends: returns the payload of a final `data:` line that had no line ending, then clears.
    public mutating func flush() -> Data? {
        var line = pending
        pending = Data()
        if line.last == 0x0D { line = line.dropLast() }
        let prefix = Data("data:".utf8)
        guard line.starts(with: prefix) else { return nil }
        var payload = line.dropFirst(prefix.count)
        if payload.first == 0x20 { payload = payload.dropFirst() }
        return payload.isEmpty ? nil : Data(payload)
    }
}
