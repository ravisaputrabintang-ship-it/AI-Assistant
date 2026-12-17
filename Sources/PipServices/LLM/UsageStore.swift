import Foundation
import os
import PipCore

/// Keeps the Gemini usage counts on this Mac (numbers only: no text, keys or screen content) and saves them
/// in UserDefaults. One shared instance, so the Gemini client and Control Center see the same counts.
public final class UsageStore: GeminiUsageSink, Sendable {
    public static let shared = UsageStore()
    private static let key = "geminiUsageLedger"

    private let ledger: OSAllocatedUnfairLock<UsageLedger>

    public init() {
        let saved = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(UsageLedger.self, from: $0) }
        self.ledger = OSAllocatedUnfairLock(initialState: saved ?? UsageLedger())
    }


    public func record(model: String, usage: GeminiUsage?) {
        mutate { $0.record(model: model, usage: usage, day: UsageLedger.dayKey(Date())) }
    }

    public func quotaHit(model: String) {
        mutate { $0.recordQuotaHit(model: model, day: UsageLedger.dayKey(Date())) }
    }

    public func snapshot() -> UsageLedger { ledger.withLock { $0 } }

    private func mutate(_ change: (inout UsageLedger) -> Void) {
        let data: Data? = ledger.withLockUnchecked { l in
            change(&l)
            return try? JSONEncoder().encode(l)
        }
        if let data { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}
