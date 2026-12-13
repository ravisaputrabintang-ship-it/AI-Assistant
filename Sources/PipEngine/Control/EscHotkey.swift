import Carbon.HIToolbox

/// Holds plain Escape (no modifiers) as a Carbon hotkey while asked to, and calls back on each press.
/// This macOS delivers no key presses of other apps to NSEvent global monitors, but Carbon hotkeys work.
/// Each holder has its own signature and id (the run's stop watcher 'PISE'/2, an approval panel 'PIPA'/3, and
/// Pip's push-to-talk 'PIPH'/1 is separate), and its handler returns `eventNotHandledErr` for any other id.
@MainActor
public final class EscHotkey {
    private nonisolated let signature: OSType
    private nonisolated let id: UInt32
    private let logName: String
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var onPress: (() -> Void)?

    public init(signature: OSType, id: UInt32, logName: String) {
        self.signature = signature
        self.id = id
        self.logName = logName
    }

    public var isHeld: Bool { hotKey != nil }

    /// Takes Esc (a no-op returning true when already held). On failure nothing stays installed and the
    /// OSStatus is logged; false means Esc is not held.
    public func hold(onPress: @escaping () -> Void) -> Bool {
        guard hotKey == nil else { return true }
        self.onPress = onPress
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let userData = Unmanaged.passUnretained(self).toOpaque()
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                               EventParamType(typeEventHotKeyID), nil,
                                               MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
                let holder = Unmanaged<EscHotkey>.fromOpaque(userData).takeUnretainedValue()
                // Other hotkeys (Pip's push-to-talk, the other Esc holder) pass through untouched.
                guard status == noErr, hotKeyID.signature == holder.signature, hotKeyID.id == holder.id else {
                    return OSStatus(eventNotHandledErr)
                }
                MainActor.assumeIsolated { holder.onPress?() }
                return noErr
            }, 1, &spec, userData, &handler)
            guard status == noErr else {
                PipLog.error("\(logName): InstallEventHandler failed status=\(status)")
                handler = nil
                self.onPress = nil
                return false
            }
        }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: signature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            PipLog.error("\(logName): Esc hotkey registration failed status=\(status)")
            release()
            return false
        }
        hotKey = ref
        return true
    }

    /// Lets go of Esc (safe to call when not held).
    public func release() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        if let handler { RemoveEventHandler(handler) }
        handler = nil
        onPress = nil
    }
}
