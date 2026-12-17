import Foundation

/// The user's one answer to "may Pip type and click for this request?". It never carries to the next turn.
public struct PlanApproval: Sendable {
    private var turn: UInt64?
    private var approved = false

    public init() {}

    public func answer(turn id: UInt64) -> Bool? { turn == id ? approved : nil }

    public mutating func record(_ ok: Bool, turn id: UInt64) {
        turn = id
        approved = ok
    }
}

/// Why a multi-step tool loop stopped.
public enum ToolLoopEnd: Sendable {
    case finished, connectionLost, stepLimit
}

/// What Pip says after a tool loop, so a task that failed or was cut off is never reported as done.
public enum ToolLoopOutcome {
    public static func closingMessage(replyText: String, toolCount: Int, lastFailure: String?, end: ToolLoopEnd) -> String? {
        switch end {
        case .connectionLost: return "I lost the connection to Gemini, so this isn't finished."
        case .stepLimit: return "I stopped after too many steps, so this may not be finished."
        case .finished:
            guard replyText.isEmpty else { return nil }
            if let lastFailure { return "I couldn't finish: \(ControlText.clip(lastFailure, limit: 160))" }
            return toolCount > 0 ? "Done." : "I didn't get an answer. Try again."
        }
    }
}
