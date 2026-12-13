import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Tells Pip when the user takes over during a run: Esc, any other key, or a click that Pip did not post itself.
/// Events Pip posts carry `MacController.eventMarker` and are ignored.
///
/// Esc is held as a Carbon hotkey (plain Escape, no modifiers) only while armed: this macOS delivers no key
/// presses of other apps to NSEvent global monitors, but Carbon hotkeys work. Other keys and clicks come from
/// the NSEvent monitors.
@MainActor
public final class StopWatcher {
    private static let escSignature: OSType = 0x5049_5345   // 'PISE', distinct from HotkeyManager's 'PIPH'
    private static let escID: UInt32 = 2

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var escHotKey: EventHotKeyRef?
    private var escHandler: EventHandlerRef?
    private var onStop: ((String) -> Void)?
    private var armed = false
    private var fired = false

    public init() {}

    /// Returns false (and starts nothing) when Accessibility is not granted, when secure event input is on
    /// (global monitors are blind then), when a monitor could not be installed, or when the Esc hotkey could
    /// not be registered (the OSStatus is logged). Callers treat false as "cannot watch, do not run".
    /// `onStop` is called on the main thread at most once per start, with "esc", "user-key" or "user-click".
    public func start(onStop: @escaping (String) -> Void) -> Bool {
        stop()
        guard Permissions.accessibilityGranted(), !IsSecureEventInputEnabled() else { return false }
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

    /// Runs `body` (which posts Pip's own plain-Esc press) with the Esc hotkey released, so the key reaches
    /// the front app instead of stopping the run; waits 150 ms (delivery is asynchronous), then takes Esc
    /// back if still armed. If Esc cannot be re-registered the run is stopped ("no-stop-watcher").
    public func releasingEsc(_ body: () -> Void) async {
        let wasHeld = escHotKey != nil
        unregisterEsc()
        body()
        guard wasHeld else { return }
        try? await Task.sleep(for: .milliseconds(150))
        if armed, !fired, !registerEsc() { fire("no-stop-watcher") }
    }

    private func fire(_ reason: String) {
        guard !fired else { return }
        fired = true
        unregisterEsc()   // Esc is held only during a run
        onStop?(reason)
    }

    private func registerEsc() -> Bool {
        guard escHotKey == nil else { return true }
        if escHandler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let userData = Unmanaged.passUnretained(self).toOpaque()
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                               EventParamType(typeEventHotKeyID), nil,
                                               MemoryLayout<EventHotKeyID>.size, nil, &id)
                // Other hotkeys (Pip's push-to-talk) pass through untouched.
                guard status == noErr, id.signature == StopWatcher.escSignature, id.id == StopWatcher.escID else {
                    return OSStatus(eventNotHandledErr)
                }
                let watcher = Unmanaged<StopWatcher>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated { watcher.fire("esc") }
                return noErr
            }, 1, &spec, userData, &escHandler)
            guard status == noErr else {
                PipLog.error("stop watcher: InstallEventHandler failed status=\(status)")
                return false
            }
        }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: Self.escSignature, id: Self.escID),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            PipLog.error("stop watcher: Esc hotkey registration failed status=\(status)")
            return false
        }
        escHotKey = ref
        return true
    }

    private func unregisterEsc() {
        if let escHotKey { UnregisterEventHotKey(escHotKey) }
        escHotKey = nil
        if let escHandler { RemoveEventHandler(escHandler) }
        escHandler = nil
    }
}
