import Carbon.HIToolbox
import PipCore

/// Global push-to-talk hotkey through Carbon's RegisterEventHotKey.
/// It reports press and release separately and needs no permission.
final class HotkeyManager {
    private static let signature: OSType = 0x5049_5048 // 'PIPH'

    private let onPress: () -> Void
    private let onRelease: () -> Void
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var isDown = false

    init(onPress: @escaping () -> Void, onRelease: @escaping () -> Void) {
        self.onPress = onPress
        self.onRelease = onRelease
        installHandler()
    }

    deinit {
        unregister()
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }

    /// Registers the key combination. Returns the Carbon status (0 means OK).
    func register(_ choice: HotkeyChoice) -> OSStatus {
        unregister()
        let modifiers: UInt32
        switch choice {
        case .optionSpace: modifiers = UInt32(optionKey)
        case .controlOptionSpace: modifiers = UInt32(controlKey | optionKey)
        }
        let id = EventHotKeyID(signature: Self.signature, id: 1)
        return RegisterEventHotKey(UInt32(kVK_Space), modifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        isDown = false
    }

    private func installHandler() {
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard status == noErr, hotKeyID.signature == HotkeyManager.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            switch GetEventKind(event) {
            case UInt32(kEventHotKeyPressed): manager.pressed()
            case UInt32(kEventHotKeyReleased): manager.released()
            default: return OSStatus(eventNotHandledErr)
            }
            return noErr
        }, specs.count, &specs, userData, &handlerRef)
        if status != noErr {
            PipLogBridge.error("InstallEventHandler failed status=\(status)")
        }
    }

    private func pressed() {
        guard !isDown else { return }   // ignore key repeat
        isDown = true
        onPress()
    }

    private func released() {
        guard isDown else { return }
        isDown = false
        onRelease()
    }
}
