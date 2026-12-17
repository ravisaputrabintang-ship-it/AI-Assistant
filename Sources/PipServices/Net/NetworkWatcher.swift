import Foundation
import Network
import os

/// Watches OS network reachability via `NWPathMonitor` (sends zero packets).
/// `@unchecked Sendable`: `monitor` runs exclusively on `queue`; shared `satisfied` state is locked by `OSAllocatedUnfairLock`.
public final class NetworkWatcher: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "local.pip.network", qos: .utility)
    private let satisfied = OSAllocatedUnfairLock<Bool?>(initialState: nil)

    public init() {}

    /// True when the current path is satisfied. Safe to read from any thread without waiting.
    public var isUp: Bool { satisfied.withLock { $0 } ?? false }

    public func start(onChange: (@Sendable (Bool) -> Void)? = nil) {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let up = path.status == .satisfied
            let changed = self.satisfied.withLock { last in
                let changed = last != up
                last = up
                return changed
            }
            if changed {
                PipLog.info("network \(up ? "up" : "down")")
                onChange?(up)
            }
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }
}
