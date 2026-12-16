import Carbon.HIToolbox
import Foundation
import PipCore
import PipServices

/// Global push-to-talk hotkey through Carbon's `RegisterEventHotKey` (press & release, zero permission required).
/// Supports presets (⌥Space, ⌃⌥Space, ⌘⇧Space) and custom user-recorded key combinations.
@MainActor
public final class HotkeyManager {
    private static let signature: OSType = 0x5049_5048 // 'PIPH'

    /// Thread-safe handle box so `deinit` can always unregister Carbon handles without Swift 6 actor-isolation errors.
    private final class HandleBox: @unchecked Sendable {
        private let lock = NSLock()
        private var hotKey: EventHotKeyRef?
        private var handler: EventHandlerRef?

        func setHandler(_ h: EventHandlerRef?) { lock.withLock { handler = h } }
        func setHotKey(_ k: EventHotKeyRef?) { lock.withLock { hotKey = k } }
        func unregisterHotKey() {
            let old: EventHotKeyRef? = lock.withLock {
                defer { hotKey = nil }
                return hotKey
            }
            if let old { UnregisterEventHotKey(old) }
        }
        func releaseAll() {
            let (k, h): (EventHotKeyRef?, EventHandlerRef?) = lock.withLock {
                defer { hotKey = nil; handler = nil }
                return (hotKey, handler)
            }
            if let k { UnregisterEventHotKey(k) }
            if let h { RemoveEventHandler(h) }
        }
    }

    private let handles = HandleBox()
    private let onPress: () -> Void
    private let onRelease: () -> Void
    private var isDown = false

    public init(onPress: @escaping () -> Void, onRelease: @escaping () -> Void) {
        self.onPress = onPress
        self.onRelease = onRelease
        installHandler()
    }

    deinit {
        handles.releaseAll()
    }

    /// Registers a preset or custom key combination. Returns Carbon OSStatus (0 = noErr).
    public func register(_ choice: HotkeyChoice, customKeyCode: UInt32 = 0, customModifiers: UInt32 = 0) -> OSStatus {
        unregister()
        let keyCode: UInt32
        let modifiers: UInt32
        switch choice {
        case .optionSpace:
            keyCode = UInt32(kVK_Space)
            modifiers = UInt32(optionKey)
        case .controlOptionSpace:
            keyCode = UInt32(kVK_Space)
            modifiers = UInt32(controlKey | optionKey)
        case .commandShiftSpace:
            keyCode = UInt32(kVK_Space)
            modifiers = UInt32(cmdKey | shiftKey)
        case .custom:
            guard customModifiers != 0 else {
                keyCode = UInt32(kVK_Space)
                modifiers = UInt32(controlKey | optionKey)
                break
            }
            keyCode = customKeyCode
            modifiers = customModifiers
        }
        let id = EventHotKeyID(signature: Self.signature, id: 1)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
        if status == noErr { handles.setHotKey(ref) }
        return status
    }

    public func unregister() {
        handles.unregisterHotKey()
        isDown = false
    }

    private func installHandler() {
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let userData = Unmanaged.passUnretained(self).toOpaque()
        var ref: EventHandlerRef?
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard status == noErr, hotKeyID.signature == HotkeyManager.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let kind = GetEventKind(event)
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            MainActor.assumeIsolated {
                switch kind {
                case UInt32(kEventHotKeyPressed): manager.pressed()
                case UInt32(kEventHotKeyReleased): manager.released()
                default: break
                }
            }
            return noErr
        }, specs.count, &specs, userData, &ref)
        if status == noErr {
            handles.setHandler(ref)
        } else {
            PipLog.error("HotkeyManager InstallEventHandler failed status=\(status)")
        }
    }

    private func pressed() {
        guard !isDown else { return }
        isDown = true
        onPress()
    }

    private func released() {
        guard isDown else { return }
        isDown = false
        onRelease()
    }
}
