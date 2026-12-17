import Foundation

/// Session memory: the last few question/answer turns, as text only (screenshots are not kept,
/// each costs ~1100 tokens). Starts fresh after a long pause or on New Chat.
public struct ChatHistory: Sendable {
    /// Turns kept (one turn = the user's question + Pip's answer).
    public static let maxTurns = 4
    /// Seconds without a question after which Pip starts a new chat on its own.
    public static let idleReset: TimeInterval = 10 * 60

    private var turns: [(user: String, assistant: String)] = []
    private var lastAt: Date?

    public init() {}

    /// The kept turns as chat messages, oldest first; empty if the last turn is too old.
    public mutating func messages(at now: Date = Date()) -> [ChatMessage] {
        if let lastAt, now.timeIntervalSince(lastAt) > Self.idleReset { clear() }
        return turns.flatMap { [ChatMessage(role: "user", content: $0.user),
                                ChatMessage(role: "assistant", content: $0.assistant)] }
    }

    public mutating func record(user: String, assistant: String, at now: Date = Date()) {
        let answer = assistant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else { return }
        turns.append((user, answer))
        if turns.count > Self.maxTurns { turns.removeFirst(turns.count - Self.maxTurns) }
        lastAt = now
    }

    public mutating func clear() {
        turns.removeAll()
        lastAt = nil
    }
}
