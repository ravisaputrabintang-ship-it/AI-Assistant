import Foundation
import os
import ServiceManagement

/// Injectable macOS Launch-at-Login manager (`SMAppService.mainApp`), allowing deterministic unit tests.
public protocol LoginItemManaging: Sendable {
    func isEnabled() -> Bool
    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool
}

/// Production Launch-at-Login manager backed by macOS `ServiceManagement.SMAppService.mainApp`.
public struct MacLoginItemManager: LoginItemManaging {
    public init() {}

    public func isEnabled() -> Bool {
        SMAppService.mainApp.status == .enabled
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool) -> Bool {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
            return true
        } catch {
            return false
        }
    }
}

/// Thread-safe test double for Launch-at-Login state transitions.
public final class MockLoginItemManager: LoginItemManaging, @unchecked Sendable {
    private let lock = NSLock()
    private var enabled: Bool
    private var _callHistory: [Bool] = []

    public init(initialEnabled: Bool = false) {
        self.enabled = initialEnabled
    }

    public var callHistory: [Bool] { lock.withLock { _callHistory } }

    public func isEnabled() -> Bool {
        lock.withLock { enabled }
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool) -> Bool {
        lock.withLock {
            self.enabled = enabled
            _callHistory.append(enabled)
        }
        return true
    }
}
