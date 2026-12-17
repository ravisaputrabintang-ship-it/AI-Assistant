import Foundation

/// Tokens one Gemini answer used, from the reply's `usageMetadata`.
public struct GeminiUsage: Equatable, Sendable {
    public var promptTokens: Int
    public var outputTokens: Int
    public init(promptTokens: Int, outputTokens: Int) {
        self.promptTokens = promptTokens
        self.outputTokens = outputTokens
    }
}

extension GeminiProtocol {
    /// `usageMetadata` of one streamed event, if it has any. Thinking tokens count as output.
    public static func usage(fromEvent json: Data) -> GeminiUsage? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let u = root["usageMetadata"] as? [String: Any] else { return nil }
        let prompt = u["promptTokenCount"] as? Int ?? 0
        let output = (u["candidatesTokenCount"] as? Int ?? 0) + (u["thoughtsTokenCount"] as? Int ?? 0)
        guard prompt > 0 || output > 0 else { return nil }
        return GeminiUsage(promptTokens: prompt, outputTokens: output)
    }
}

/// Where the Gemini client reports what each request used.
public protocol GeminiUsageSink: Sendable {
    func record(model: String, usage: GeminiUsage?)
    func quotaHit(model: String)
}

/// What Pip has used of Gemini, per day and model, counted on this Mac. Google does not tell an app how much
/// quota or credit is left, so these are Pip's own counts (requests, tokens, and how often the free limit hit).
public struct UsageLedger: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var requests = 0
        public var promptTokens = 0
        public var outputTokens = 0
        public var quotaHits = 0
        public var tokens: Int { promptTokens + outputTokens }
        public init(requests: Int = 0, promptTokens: Int = 0, outputTokens: Int = 0, quotaHits: Int = 0) {
            self.requests = requests; self.promptTokens = promptTokens
            self.outputTokens = outputTokens; self.quotaHits = quotaHits
        }
    }

    public static let keepDays = 30
    public private(set) var days: [String: [String: Entry]] = [:]

    public init() {}

    public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    public mutating func record(model: String, usage: GeminiUsage?, day: String) {
        var e = days[day]?[model] ?? Entry()
        e.requests += 1
        e.promptTokens += usage?.promptTokens ?? 0
        e.outputTokens += usage?.outputTokens ?? 0
        days[day, default: [:]][model] = e
        prune()
    }

    public mutating func recordQuotaHit(model: String, day: String) {
        var e = days[day]?[model] ?? Entry()
        e.quotaHits += 1
        days[day, default: [:]][model] = e
        prune()
    }

    private mutating func prune() {
        guard days.count > Self.keepDays else { return }
        for key in days.keys.sorted().dropLast(Self.keepDays) { days[key] = nil }
    }

    /// One row per model for `day`, busiest first.
    public func rows(day: String) -> [UsageRow] {
        (days[day] ?? [:]).map { UsageRow(model: $0.key, entry: $0.value) }
            .sorted { ($0.entry.requests, $0.model) > ($1.entry.requests, $1.model) }
    }

    /// Everything kept (up to 30 days), per model.
    public func rowsAllKept() -> [UsageRow] {
        var sum: [String: Entry] = [:]
        for models in days.values {
            for (m, e) in models {
                var t = sum[m] ?? Entry()
                t.requests += e.requests; t.promptTokens += e.promptTokens
                t.outputTokens += e.outputTokens; t.quotaHits += e.quotaHits
                sum[m] = t
            }
        }
        return sum.map { UsageRow(model: $0.key, entry: $0.value) }
            .sorted { ($0.entry.requests, $0.model) > ($1.entry.requests, $1.model) }
    }
}

public struct UsageRow: Equatable, Sendable, Identifiable {
    public var model: String
    public var entry: UsageLedger.Entry
    public var id: String { model }
    public init(model: String, entry: UsageLedger.Entry) { self.model = model; self.entry = entry }

    /// "12 requests · 18.4K tokens · free limit hit 2×"
    public var text: String {
        var parts = ["\(entry.requests) request\(entry.requests == 1 ? "" : "s")", "\(Self.compact(entry.tokens)) tokens"]
        if entry.quotaHits > 0 { parts.append("free limit hit \(entry.quotaHits)×") }
        return parts.joined(separator: " · ")
    }

    static func compact(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }
}
