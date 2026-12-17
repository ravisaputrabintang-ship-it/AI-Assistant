/// One message of a conversation, as `PromptBuilder` and `ChatHistory` hold it. Gemini turns are built from these.
public struct ChatMessage: Codable, Equatable, Sendable {
    public var role: String
    public var content: String
    /// Base64-encoded images (no data: prefix).
    public var images: [String]?

    public init(role: String, content: String, images: [String]? = nil) {
        self.role = role
        self.content = content
        self.images = images
    }
}
