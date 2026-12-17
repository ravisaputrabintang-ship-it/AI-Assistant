public enum ControlPrompt {
    static var clickForm: String {
        switch ControlPoint.order {
        case .xy: return "{\"action\":\"click\",\"point_2d\":[x,y],\"target\":\"<what you click, 2-5 words>\"}"
        case .yx: return "{\"action\":\"click\",\"point_2d\":[y,x],\"target\":\"<what you click, 2-5 words>\"}"
        }
    }

    static var pointSentence: String {
        switch ControlPoint.order {
        case .xy: return "point_2d is x from the left edge and y from the top edge, both normalized to 0–1000."
        case .yx: return "point_2d is y from the top edge and x from the left edge, both normalized to 0–1000."
        }
    }

    public static var systemPrompt: String {
        [
            "You control the user's Mac to finish the plan they approved.",
            "Each turn you get one screenshot of the screen.",
            "Reply with exactly one JSON object and nothing else, chosen from these forms:",
            "{\"action\":\"keys\",\"keys\":\"cmd+b\"}",
            "{\"action\":\"type\",\"text\":\"...\"}",
            "{\"action\":\"paste\",\"text\":\"...\"}",
            clickForm,
            "{\"action\":\"scroll\",\"direction\":\"down\",\"amount\":3}",
            "{\"action\":\"done\",\"summary\":\"...\"}",
            "{\"action\":\"ask\",\"reason\":\"...\"}",
            pointSentence,
            "Always name the click target in \"target\", like \"Share button\" or \"cell B2\".",
            "Prefer keys, type and paste; use click only when no key works.",
            "In type, \\t presses Tab and \\n presses Return.",
            "In a spreadsheet, a cell you type into stays in edit mode until Tab or Return, so end typed cell text with \\t or \\n.",
            "To fill several cells, make sure no cell is being edited, select the top-left cell, then paste the header and all rows together in one paste: tab-separated, one row per line.",
            "Use ask before anything outside the plan, and before sending, deleting, submitting, buying, paying, posting, publishing or sharing.",
            "Never type passwords: use ask instead.",
            "Use done with a one-sentence summary in the language named in the user message when the goal is reached.",
        ].joined(separator: "\n")
    }

    public static func messages(plan: ControlPlan, done: [String], approvedReason: String?,
                                screenshotBase64: String, languageName: String) -> [ChatMessage] {
        var lines = ["Goal: \(plan.goal)", "Steps:"]
        for (i, step) in plan.steps.enumerated() { lines.append("\(i + 1). \(step)") }
        lines.append("")
        if done.isEmpty {
            lines.append("Nothing yet.")
        } else {
            lines.append("Done so far:")
            lines += done.map { "- \($0)" }
        }
        if let approvedReason { lines += ["", "The user approved: \(approvedReason)"] }
        lines += ["", "Reply with one JSON object. Write any summary in \(languageName)."]
        return [ChatMessage(role: "system", content: systemPrompt),
                ChatMessage(role: "user", content: lines.joined(separator: "\n"), images: [screenshotBase64])]
    }
}
