/// Keeps the local model in memory only while it may answer: unloaded while Gemini answers (frees about
/// 2.7 GB on the user's 8 GB Mac, measured 2026-12-13), loaded again when Pip goes offline.
public struct LocalModelKeeper: Sendable {
    public enum Action: Equatable, Sendable { case load, unload }

    private enum State { case unknown, loaded, unloaded }
    private var state = State.unknown

    public init() {}

    /// What to do now that `brain` would answer the next question; nil when the model is already right.
    public mutating func update(for brain: Brain) -> Action? {
        switch brain {
        case .online:
            guard state != .unloaded else { return nil }
            state = .unloaded
            return .unload
        case .local:
            guard state != .loaded else { return nil }
            state = .loaded
            return .load
        }
    }

    /// The last load or unload failed: the next `update` sends its request again.
    public mutating func markUnknown() { state = .unknown }
}
