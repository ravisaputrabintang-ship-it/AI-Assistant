public enum LanguagePlacement: Sendable {
    /// Language in the system prompt (and a reminder at the end of the user message).
    case system
    /// System prompt identical every turn (cache-friendly); language only at the end of the user message.
    case afterImage
}

public enum PromptBuilder {
    static let languageLine = "Always reply in the user's language: {language}."
    static let general = "If the user mixes languages, answer in the main one. Keep answers short and spoken-style."
    static let screen = "You can see a screenshot of the user's screen. If asked where something is or to point, "
        + "end with one line: POINT {\"point_2d\":[x,y],\"label\":\"...\"} using 0–1000 coordinates of the screenshot."
    static let act = "If the user asks you to do something on their screen for them (type, fill in, make, add or change "
        + "something), don't explain how: reply with one short sentence and end with one line: "
        + "PLAN {\"goal\":\"...\",\"steps\":[\"...\",\"...\"]} with 3 to 10 short steps in the user's language. "
        + "Pip shows the plan and does it only after the user agrees. "
        + "For a table in a spreadsheet, plan one paste of the whole table, header included."
    static let paste = "If the user asks you to put a table or text into their app, write it and end with one line: "
        + "PASTE {\"text\":\"...\"} where table columns are separated by \\t and rows by \\n."
    static let directExecutionDirective =
        "You control the user's desktop across ALL applications (browsers like Canva/Figma/Docs/Sheets, video editors like CapCut/DaVinci Resolve, messaging apps, IDEs, and native macOS apps). "
        + "ZERO-FRICTION RULE: Infer the user's intent from the Frontmost App context, preloaded UI elements, and screenshot, and execute immediately via tools using sensible defaults. "
        + "NEVER ask redundant clarifying questions (such as 'Which app?', 'Where should I click?', or 'Would you like me to do that?') and NEVER explain manual steps when a tool can perform the action directly. "
        + "For GUI interactions: use preloaded [Active Window UI Elements] element_id first; for canvas/timeline/WebGL apps (Canva, CapCut, DaVinci, Blender, Sheets grid), use normalized [y,x] (0-1000, y from top, x from left), ui_move_mouse hover, ui_drag, targeted ui_scroll, modifier clicks (shift/cmd/option), inject_text, and ui_keys. "
        + "DESTRUCTIVE-ONLY CONFIRMATION RULE: Execute all non-destructive navigation, creation, editing, formatting, drafting, and selection tools directly. "
        + "Call request_confirmation ONLY when an action is destructive/irreversible (deleting files, sending external messages/emails, submitting payments, overwriting work) AND its target is genuinely ambiguous."

    public static let unclearBelow: Float = 0.5
    static let unclearHint = "(This was heard unclearly. If it makes no sense, say you didn't catch it "
        + "and ask the user to say it again.)"

    public static func isUnclear(confidence: Float?) -> Bool {
        guard let confidence else { return false }
        return confidence < unclearBelow
    }

    /// System prompt builder. Preserves exact backward-compatible output when `directExecution == false` and `context == nil`.
    public static func systemPrompt(languageName: String?, withScreen: Bool = true,
                                    canAct: Bool = false, canPaste: Bool = false,
                                    directExecution: Bool = false,
                                    context: ContextEnvelope? = nil) -> String {
        var parts: [String] = []
        if let languageName { parts.append(languageLine.replacingOccurrences(of: "{language}", with: languageName)) }
        parts.append(general)
        if directExecution {
            parts.append(directExecutionDirective)
        } else {
            if withScreen { parts.append(screen) }
            if canAct { parts.append(act) }
            if canPaste { parts.append(paste) }
        }
        if let context {
            parts.append(context.promptBlock())
        }
        return parts.joined(separator: " ")
    }

    public static func messages(history: [ChatMessage], userText: String, languageName: String,
                                imageBase64: String?, placement: LanguagePlacement,
                                unclear: Bool = false, canAct: Bool = false, canPaste: Bool = false,
                                directExecution: Bool = false,
                                context: ContextEnvelope? = nil) -> [ChatMessage] {
        let system = systemPrompt(languageName: placement == .system ? languageName : nil,
                                  withScreen: imageBase64 != nil, canAct: canAct, canPaste: canPaste,
                                  directExecution: directExecution, context: context)
        let hint = unclear ? "\(unclearHint) " : ""
        let user = ChatMessage(role: "user", content: "\(userText)\n\n\(hint)(Reply in \(languageName).)",
                               images: imageBase64.map { [$0] })
        return [ChatMessage(role: "system", content: system)] + history + [user]
    }
}
