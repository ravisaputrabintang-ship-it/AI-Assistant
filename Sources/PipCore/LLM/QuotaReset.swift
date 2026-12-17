import Foundation

/// When Gemini's free daily quota resets: midnight Pacific time (Google's rule for requests per day).
public enum QuotaReset {
    public static let timeZone = TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -8 * 3600) ?? .gmt

    /// The next midnight in Pacific time after `now`.
    public static func next(after now: Date) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let today = cal.startOfDay(for: now)
        return cal.date(byAdding: .day, value: 1, to: today) ?? now.addingTimeInterval(86_400)
    }

    /// "2h 14m" (or "14m", or "under a minute") until `reset`.
    public static func remainingText(until reset: Date, now: Date) -> String {
        let secs = max(0, Int(reset.timeIntervalSince(now)))
        let h = secs / 3600, m = (secs % 3600) / 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m" }
        return "under a minute"
    }

    /// "15:00" in the given zone (the user's own zone in the app).
    public static func clockText(_ reset: Date, in zone: TimeZone) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        let c = cal.dateComponents([.hour, .minute], from: reset)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}
