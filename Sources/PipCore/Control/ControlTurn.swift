import Foundation

/// What happens to an action after the user clicked Do it on one of Pip's own asks and its facts were read again.
public enum ControlAfterApproval: Equatable, Sendable {
    case perform
    /// A reason the user hasn't seen yet (e.g. a risky label behind "Another app is in front."): ask with it.
    case ask(String)
    /// `reason` goes to the log (`control stop reason=…`), `message` is shown and spoken.
    case stop(reason: String, message: String)
}

/// Pure decisions for one control run's turns: what the panels show, the retry request after an
/// unparsable reply, the working bubble's step, and what Pip says when a run ends.
/// Anything the model or a page wrote goes through `ControlText.clip` here, before a panel or the voice.
public enum ControlTurn {
    /// Sent (after the model's bad reply) when a step reply held no parsable action.
    public static let retryNote = "Reply with one JSON object only."
    /// Most plan steps the approval panel lists; the rest become "+N more".
    public static let maxShownSteps = 8

    /// "1. …" lines for the plan panel and the voice, at most `cap` steps, then "+N more".
    public static func planLines(_ steps: [String], cap: Int = maxShownSteps) -> [String] {
        var lines = steps.prefix(cap).enumerated().map { "\($0.offset + 1). \(ControlText.clip($0.element))" }
        if steps.count > cap { lines.append("+\(steps.count - cap) more") }
        return lines
    }

    /// A Pip check's ask shows its reason and the action it would perform next; a model `ask`
    /// (`pending` nil) shows only its reason.
    public static func askLines(reason: String, pending: ControlAction?) -> [String] {
        var lines = [ControlText.clip(reason)]
        if let pending { lines.append(ControlText.clip("Next: " + pending.promptDescription)) }
        return lines
    }

    /// After Do it on a Pip-check ask, with the action's facts read again (`recheck` is `ControlRun.check` on them).
    /// `ControlRun.check` reports only the first rule that trips, so approving one reason ("Another app is in
    /// front.") must not approve another the user never saw ("This looks like a "Delete" button.").
    /// - a stop rule (password field, the cap) → stop;
    /// - the target app still not in front → stop;
    /// - an ask with a reason other than `approved` → ask once more with it, unless this action was already
    ///   asked about a second time (`reasked`): then perform. One new reason per action at most, so no loops;
    /// - otherwise (no rule trips, or the reason already approved) → perform.
    /// (`.finish` can't come back here: a `done` action never gets a Pip-check ask.)
    public static func afterApproval(approved: String, reasked: Bool, frontmostIsTarget: Bool,
                                     recheck: ControlDecision, performed: Int) -> ControlAfterApproval {
        if case .stop(let message) = recheck { return .stop(reason: "check", message: message) }
        guard frontmostIsTarget else {
            return .stop(reason: "other-app",
                         message: "The app I was working in isn't in front, so I stopped after \(actions(performed)).")
        }
        if case .askUser(let reason) = recheck, reason != approved, !reasked { return .ask(reason) }
        return .perform
    }

    /// The same request again with the bad reply as the model's turn and the one-line note after it.
    public static func retryMessages(_ base: [ChatMessage], badReply: String) -> [ChatMessage] {
        base + [ChatMessage(role: "assistant", content: badReply), ChatMessage(role: "user", content: retryNote)]
    }

    /// The bubble's "Step n of total" and label: the plan step at min(performed, last). Actions don't map
    /// one to one onto plan steps, so the number never goes past the plan's length.
    public static func working(performed: Int, steps: [String]) -> (step: Int, label: String) {
        guard !steps.isEmpty else { return (performed + 1, "") }
        let i = min(max(performed, 0), steps.count - 1)
        return (i + 1, steps[i])
    }

    /// "1 action", "3 actions".
    public static func actions(_ n: Int) -> String { n == 1 ? "1 action" : "\(n) actions" }

    /// What Pip shows and says when a run is stopped for `reason`.
    public static func stopMessage(reason: String, performed: Int) -> String {
        switch reason {
        case "esc", "user-key", "user-click", "hotkey": return "Stopped."
        case "cancelled": return "Cancelled."
        case "quota": return "Gemini's free limit was reached, so I stopped after \(actions(performed))."
        case "internet off": return "Allow Internet was turned off, so I stopped after \(actions(performed))."
        case "offline": return "The internet connection dropped, so I stopped after \(actions(performed))."
        default: return "Gemini didn't answer, so I stopped after \(actions(performed))."
        }
    }

    /// The stop reason a failed Gemini request stands for (logged as `control stop reason=…`).
    public static func stopReason(for error: Error) -> String {
        switch error as? GeminiError {
        case .failure(.quota): return "quota"
        case .blocked: return "internet off"
        case .noKey: return "gemini-no-key"
        case .failure(let f): return "gemini-\(f.logReason)"
        case nil: return "gemini-unknown"
        }
    }

    /// The model's `done` summary as Pip shows and says it: one line, at most 200 characters.
    public static func summary(_ s: String) -> String {
        let clipped = ControlText.clip(s, limit: 200)
        return clipped.isEmpty ? "Done." : clipped
    }
}
