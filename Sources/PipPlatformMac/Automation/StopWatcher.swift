import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os
import PipServices

/// Detects user takeover during autonomous UI automation: Esc, user keys, or user mouse clicks.
/// Ignores Pip's own posted events via `MacController.eventMarker`.
@MainActor
public final class StopWatcher {
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private let esc = EscHotkey(signature: 0x5049_5345, id: 2, logName: "stop watcher")
    private var onStop: ((String) -> Void)?
    private var armed = false
    public var isArmed: Bool { armed }
    private var fired = false

    public init() {}

    /// Starts watching. When `allowSecureFallback` is true, Carbon `Esc` still arms even if a background app
    /// left `IsSecureEventInputEnabled()` stuck on.
    public func start(allowSecureFallback: Bool = false, onStop: @escaping (String) -> Void) -> Bool {
        stop()
        guard Permissions.accessibilityGranted() else { return false }
        let secureOn = IsSecureEventInputEnabled()
        if secureOn && !allowSecureFallback { return false }

        fired = false
        self.onStop = onStop
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown]
        let handle: (NSEvent) -> Void = { [weak self] event in
            guard let self, !self.fired else { return }
            if let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == MacController.eventMarker { return }
            self.fire(event.type == .keyDown ? (event.keyCode == UInt16(kVK_Escape) ? "esc" : "user-key") : "user-click")
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated { handle(event) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated { handle(event) }
            return event
        }
        guard globalMonitor != nil, localMonitor != nil else {
            stop()
            return false
        }
        armed = true
        guard registerEsc() else {
            stop()
            return false
        }
        return true
    }

    public func stop() {
        armed = false
        unregisterEsc()
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        onStop = nil
    }

    public func releasingEsc(_ body: () -> Void) async {
        let wasHeld = esc.isHeld
        unregisterEsc()
        body()
        guard wasHeld else { return }
        try? await Task.sleep(for: .milliseconds(150))
        if armed, !fired, !registerEsc() { fire("no-stop-watcher") }
    }

    private func fire(_ reason: String) {
        guard !fired else { return }
        fired = true
        unregisterEsc()
        onStop?(reason)
    }

    private func registerEsc() -> Bool {
        esc.hold { [weak self] in self?.fire("esc") }
    }

    private func unregisterEsc() { esc.release() }
}
