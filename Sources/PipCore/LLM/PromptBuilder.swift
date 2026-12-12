public enum LanguagePlacement: Sendable {
    /// Language in the system prompt (and a reminder at the end of the user message).
    case system
    /// System prompt identical every turn (cache-friendly); language only at the end of the user message.
    case afterImage
}

public enum PromptBuilder {
    static let languageLine = "Always reply in the user's language: {language}."
    static let general = "If the user mixes languages, answer in the main one. Keep answers short and spoken-style. "
        + "The question comes from speech recognition and may be misheard. If it makes no sense, "
        + "say briefly that you didn't catch it and ask the user to say it again."
    static let screen = "You can see a screenshot of the user's screen. If asked where something is or to point, "
        + "end with one line: POINT {\"point_2d\":[x,y],\"label\":\"...\"} using 0–1000 coordinates of the screenshot."

    /// The plan's exact system prompt. With nil the language sentence is left out; with
    /// `withScreen` false the screenshot sentences are left out (no screenshot is sent).
    public static func systemPrompt(languageName: String?, withScreen: Bool = true) -> String {
        var parts: [String] = []
        if let languageName { parts.append(languageLine.replacingOccurrences(of: "{language}", with: languageName)) }
        parts.append(general)
        if withScreen { parts.append(screen) }
        return parts.joined(separator: " ")
    }

    public static func messages(history: [ChatMessage], userText: String, languageName: String,
                                imageBase64: String?, placement: LanguagePlacement) -> [ChatMessage] {
        let system = systemPrompt(languageName: placement == .system ? languageName : nil,
                                  withScreen: imageBase64 != nil)
        let user = ChatMessage(role: "user", content: "\(userText)\n\n(Reply in \(languageName).)",
                               images: imageBase64.map { [$0] })
        return [ChatMessage(role: "system", content: system)] + history + [user]
    }
}
