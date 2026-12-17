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

/// Events yielded from a streamed Gemini response (text tokens and/or native function calls).
public enum GeminiStreamEvent: Equatable, Sendable {
    case text(String)
    case functionCall(ToolCall)
}

/// Pure encoding and parsing for Gemini's streamGenerateContent & Interactions Neural TTS APIs. No networking.
public enum GeminiProtocol {
    public static let outputCap = 1024
    public static let toolOutputCap = 2048

    /// No thinking field is sent, so the model default applies (minimal on flash-lite). Sending "minimal" would
    /// error on gemini-3.8-flash if the model setting is changed. Measured 12/12.
    public static let defaultThinking: ThinkingSetting? = nil

    /// Builds the JSON request body from Pip's chat messages (classic call, no tools).
    public static func body(messages: [ChatMessage], thinking: ThinkingSetting?) throws -> Data {
        try bodyWithTools(messages: messages, thinking: thinking, functionDeclarations: nil,
                          enableGoogleSearch: false, maxOutputTokens: outputCap)
    }

    /// Builds a JSON request body supporting native Gemini Function Calling, multi-turn function responses,
    /// and optional Google Search Grounding.
    public static func bodyWithTools(messages: [ChatMessage],
                                     thinking: ThinkingSetting?,
                                     functionDeclarations: [[String: Any]]? = nil,
                                     enableGoogleSearch: Bool = false,
                                     extraTurns: [[String: Any]] = [],
                                     maxOutputTokens: Int = toolOutputCap) throws -> Data {
        var root: [String: Any] = [:]
        var contents: [[String: Any]] = []
        var systemParts: [String] = []

        for m in messages {
            if m.role == "system" {
                if !m.content.isEmpty { systemParts.append(m.content) }
                continue
            }
            var parts: [[String: Any]] = (m.images ?? []).map {
                ["inlineData": ["mimeType": "image/jpeg", "data": $0]]
            }
            if !m.content.isEmpty { parts.append(["text": m.content]) }
            if parts.isEmpty { continue }
            contents.append(["role": m.role == "assistant" ? "model" : "user", "parts": parts])
        }
        contents.append(contentsOf: extraTurns)

        if !systemParts.isEmpty {
            root["systemInstruction"] = ["parts": [["text": systemParts.joined(separator: "\n\n")]]]
        }
        root["contents"] = contents

        var tools: [[String: Any]] = []
        if let decls = functionDeclarations, !decls.isEmpty {
            tools.append(["functionDeclarations": decls])
        }
        if enableGoogleSearch {
            tools.append(["google_search": [String: Any]()])
        }
        if !tools.isEmpty {
            root["tools"] = tools
        }

        var config: [String: Any] = ["maxOutputTokens": maxOutputTokens]
        if let t = thinking, let first = t.fieldPath.first {
            config[first] = nested(Array(t.fieldPath.dropFirst()), t.value)
        }
        root["generationConfig"] = config
        return try JSONSerialization.data(withJSONObject: root)
    }

    /// One round of a tool loop: the model's calls (with their thought signatures) in one turn,
    /// then every result in one turn.
    public static func toolTurns(calls: [ToolCall], results: [ToolExecutionResult]) -> [[String: Any]] {
        var asked: [[String: Any]] = []
        var answered: [[String: Any]] = []
        for (call, result) in zip(calls, results) {
            var part: [String: Any] = ["functionCall": ["name": call.name, "args": call.decodeArguments()]]
            if let signature = call.thoughtSignature { part["thoughtSignature"] = signature }
            asked.append(part)
            let response: Any = (try? JSONSerialization.jsonObject(with: Data(result.outputJSON.utf8)))
                ?? ["result": result.summary, "ok": result.succeeded]
            answered.append(["functionResponse": ["name": call.name, "response": response]])
        }
        guard !asked.isEmpty else { return [] }
        return [["role": "model", "parts": asked], ["role": "user", "parts": answered]]
    }

    private static func nested(_ path: [String], _ value: String) -> Any {
        guard let first = path.first else { return value }
        return [first: nested(Array(path.dropFirst()), value)]
    }

    /// The text of `candidates[0].content.parts[]` joined; nil when there is none.
    public static func text(fromEvent json: Data) -> String? {
        let texts = events(fromEvent: json).compactMap { ev -> String? in
            if case .text(let s) = ev { return s }
            return nil
        }
        let joined = texts.joined()
        return joined.isEmpty ? nil : joined
    }

    /// Parses both streamed text chunks and structured `functionCall` parts from one SSE payload.
    public static func events(fromEvent json: Data) -> [GeminiStreamEvent] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else { return [] }
        var out: [GeminiStreamEvent] = []
        for part in parts {
            if let text = part["text"] as? String, !text.isEmpty {
                out.append(.text(text))
            }
            if let fc = part["functionCall"] as? [String: Any],
               let name = fc["name"] as? String, !name.isEmpty {
                let args = fc["args"] ?? [String: Any]()
                let argsData = (try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])) ?? Data("{}".utf8)
                let argsJSON = String(decoding: argsData, as: UTF8.self)
                let id = (fc["id"] as? String) ?? UUID().uuidString
                out.append(.functionCall(ToolCall(id: id, name: name, argumentsJSON: argsJSON,
                                                  thoughtSignature: part["thoughtSignature"] as? String)))
            }
        }
        return out
    }

    /// `error.status` from an error response body, e.g. "RESOURCE_EXHAUSTED".
    public static func errorStatus(fromBody body: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = root["error"] as? [String: Any] else { return nil }
        return error["status"] as? String
    }
}

/// Pure encoding & SSE chunk parsing for Gemini 3.8 Flash-Lite Neural TTS via `/v1beta/interactions`.
/// Streaming returns headerless 24 kHz mono 16-bit signed little-endian PCM (`audio/l16`).
public enum GeminiTTSProtocol {
    public static let sampleRate: Double = 24_000
    public static let defaultModel = "gemini-3.8-flash-lite-tts"

    public static func requestBody(text: String, voice: String = "Kore", style: String? = nil,
                                   model: String = defaultModel) throws -> Data {
        var contentItem: [String: Any] = ["type": "text", "text": text]
        if let style, !style.isEmpty {
            contentItem["annotations"] = [["type": "speech_metadata", "style": style]]
        }
        let payload: [String: Any] = [
            "model": model,
            "input": [[
                "type": "user_input",
                "content": [contentItem],
            ]],
            "response_format": ["type": "audio"],
            "generation_config": [
                "speech_config": [["voice": voice]],
            ],
            "stream": true,
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    /// Extracts raw PCM bytes from a streaming Interactions SSE JSON event (`step.delta` -> `delta.type == "audio"`).
    public static func audioChunk(fromEvent json: Data) -> Data? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return nil }
        if let delta = root["delta"] as? [String: Any],
           (delta["type"] as? String) == "audio",
           let b64 = delta["data"] as? String,
           let pcm = Data(base64Encoded: b64), !pcm.isEmpty {
            return pcm
        }
        return nil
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
