import Foundation
import Network
import os

/// Whether the Mac has a usable network path (Wi-Fi, Ethernet…), from Network.framework's `NWPathMonitor`.
/// It only watches the interfaces and sends nothing. The value can lag a moment behind; that's fine,
/// because a failed online try falls back to the local model.
/// `@unchecked Sendable`: the monitor reports on its own queue and the only shared state is behind a lock.
public final class NetworkWatcher: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "local.pip.network", qos: .utility)
    /// The last path status seen: nil until the first report.
    private let satisfied = OSAllocatedUnfairLock<Bool?>(initialState: nil)

    public init() {}

    /// True when the current path is satisfied. Never waits on the network; safe to read from any thread.
    public var isUp: Bool { satisfied.withLock { $0 } ?? false }

    /// Starts watching. Call once. Logs only when the status changes, and then calls `onChange` (on the
    /// watcher's queue) with the new status; the first report always counts as a change.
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
