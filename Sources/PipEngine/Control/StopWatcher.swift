import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Tells Pip when the user takes over during a run: Esc, any other key, or a click that Pip did not post itself.
/// Events Pip posts carry `MacController.eventMarker` and are ignored.
@MainActor
public final class StopWatcher {
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var fired = false

    public init() {}

    /// Returns false (and starts nothing) when Accessibility is not granted, when secure event input is on
    /// (global monitors are blind then), or when a monitor could not be installed. Callers treat false as
    /// "cannot watch, do not run". `onStop` is called on the main thread at most once per start, with
    /// "esc", "user-key" or "user-click".
    public func start(onStop: @escaping (String) -> Void) -> Bool {
        stop()
        guard Permissions.accessibilityGranted(), !IsSecureEventInputEnabled() else { return false }
        fired = false
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown]
        let handle: (NSEvent) -> Void = { [weak self] event in
            guard let self, !self.fired else { return }
            if let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == MacController.eventMarker { return }
            let reason: String
            switch event.type {
            case .keyDown: reason = event.keyCode == UInt16(kVK_Escape) ? "esc" : "user-key"
            default: reason = "user-click"
            }
            self.fired = true
            onStop(reason)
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
        return true
    }

    public func stop() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
    }
}
