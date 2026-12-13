// Ollama /api/chat request and streamed response shapes (https://github.com/ollama/ollama/blob/main/docs/api.md).

public struct ChatMessage: Codable, Equatable, Sendable {
    public var role: String
    public var content: String
    /// Base64-encoded images (no data: prefix), for vision models.
    public var images: [String]?

    public init(role: String, content: String, images: [String]? = nil) {
        self.role = role
        self.content = content
        self.images = images
    }
}

public struct ChatOptions: Encodable, Sendable {
    public var num_ctx = 8192
    public var temperature = 0.3
    public var num_predict: Int?

    public init(num_predict: Int? = nil) {
        self.num_predict = num_predict
    }
}

public struct ChatRequest: Encodable, Sendable {
    public var model: String
    public var messages: [ChatMessage]
    public var stream = true
    public var keep_alive = "30m"
    public var options = ChatOptions()

    public init(model: String, messages: [ChatMessage], options: ChatOptions = ChatOptions()) {
        self.model = model
        self.messages = messages
        self.options = options
    }

    /// Asks Ollama to drop `model` from memory now: no messages and keep_alive 0 (Ollama replies
    /// done_reason "unload"; tried 2026-12-13). It doesn't load the model if it wasn't loaded.
    public static func unload(model: String) -> ChatRequest {
        var r = ChatRequest(model: model, messages: [])
        r.keep_alive = "0s"
        return r
    }
}

public struct ChatChunk: Decodable, Sendable {
    public var message: ChatMessage?
    public var done: Bool
    public var done_reason: String?
    public var total_duration: Int64?
    public var load_duration: Int64?
    public var prompt_eval_count: Int64?
    public var prompt_eval_duration: Int64?
    public var eval_count: Int64?
    public var eval_duration: Int64?
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case message, done, done_reason, total_duration, load_duration, prompt_eval_count,
             prompt_eval_duration, eval_count, eval_duration, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        message = try c.decodeIfPresent(ChatMessage.self, forKey: .message)
        // An error line ({"error": "..."}) has no "done".
        done = try c.decodeIfPresent(Bool.self, forKey: .done) ?? false
        done_reason = try c.decodeIfPresent(String.self, forKey: .done_reason)
        total_duration = try c.decodeIfPresent(Int64.self, forKey: .total_duration)
        load_duration = try c.decodeIfPresent(Int64.self, forKey: .load_duration)
        prompt_eval_count = try c.decodeIfPresent(Int64.self, forKey: .prompt_eval_count)
        prompt_eval_duration = try c.decodeIfPresent(Int64.self, forKey: .prompt_eval_duration)
        eval_count = try c.decodeIfPresent(Int64.self, forKey: .eval_count)
        eval_duration = try c.decodeIfPresent(Int64.self, forKey: .eval_duration)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

public enum OllamaError: Error, Equatable, Sendable {
    case notRunning
    case interrupted
    case modelMissing(String)
    case http(Int, String)
    case server(String)
    case blockedHost(String)

    public var userMessage: String {
        switch self {
        case .notRunning: return "Ollama isn't running. Start it with: brew services start ollama"
        case .interrupted: return "Lost the connection to Ollama in the middle of the answer."
        case .modelMissing(let m): return "The model \(m) isn't installed. Run: ollama pull \(m)"
        case .http(let code, _): return "Ollama answered with an error (HTTP \(code))."
        case .server(let m): return "Ollama reported an error: \(m)"
        case .blockedHost(let h): return "Blocked a request to \(h): Pip only talks to this Mac."
        }
    }
}
