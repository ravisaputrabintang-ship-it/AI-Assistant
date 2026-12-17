import Foundation

/// Remembers what Pip said a moment ago, so a hands-free capture that is only Pip's own voice coming back
/// through the microphone is not answered as a new question (the loop seen on 2026-12-17: Pip said
/// "I'm sorry, but I don't understand your request", barge-in fired on that, the capture was transcribed as
/// "I'm sorry", Pip answered it, and so on). Echo cancellation is off, so this check is on the text.
public struct EchoGuard: Sendable {
    /// How long a spoken sentence still counts as something the microphone may be hearing.
    public static let window: TimeInterval = 20
    /// A transcript of at least this many words is an echo when this share of its words was just said.
    public static let longWordCount = 4
    public static let sharedWordShare = 0.8

    private var spoken: [(units: [String], at: Date)] = []

    public init() {}

    /// Call with each piece of text queued for speech.
    public mutating func recordSpoken(_ text: String, at date: Date) {
        let units = RepetitionGuard.units(text)
        guard !units.isEmpty else { return }
        spoken.append((units, date))
        spoken.removeAll { date.timeIntervalSince($0.at) > Self.window }
    }

    /// True when `heard` is, word for word, something Pip said within the window. A short transcript (up to
    /// three words) must be an unbroken run of Pip's words; a longer one only needs most of its words to match.
    public func isEcho(_ heard: String, now: Date) -> Bool {
        let h = RepetitionGuard.units(heard)
        guard !h.isEmpty else { return false }
        let recent = spoken.filter { now.timeIntervalSince($0.at) <= Self.window }.flatMap(\.units)
        guard !recent.isEmpty else { return false }
        if h.count >= Self.longWordCount {
            let said = Set(recent)
            let shared = h.filter { said.contains($0) }.count
            return Double(shared) / Double(h.count) >= Self.sharedWordShare
        }
        guard recent.count >= h.count else { return false }
        for start in 0...(recent.count - h.count) where Array(recent[start..<start + h.count]) == h {
            return true
        }
        return false
    }

    public mutating func reset() { spoken.removeAll() }
}
