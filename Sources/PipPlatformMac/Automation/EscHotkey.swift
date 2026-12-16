import Carbon.HIToolbox
import Foundation
import PipServices

/// Holds plain Escape (no modifiers) as a Carbon hotkey while active, with guaranteed `deinit` cleanup
/// so a torn-down owner can never leak a dangling pointer or hijack system-wide Escape.
@MainActor
public final class EscHotkey {
    private final class HandleBox: @unchecked Sendable {
        private let lock = NSLock()
        private var hotKey: EventHotKeyRef?
        private var handler: EventHandlerRef?

        var isHeld: Bool { lock.withLock { hotKey != nil } }
        var hasHandler: Bool { lock.withLock { handler != nil } }
        func setHandler(_ h: EventHandlerRef?) { lock.withLock { handler = h } }
        func setHotKey(_ k: EventHotKeyRef?) { lock.withLock { hotKey = k } }
        func releaseAll() {
            let (k, h): (EventHotKeyRef?, EventHandlerRef?) = lock.withLock {
                defer { hotKey = nil; handler = nil }
                return (hotKey, handler)
            }
            if let k { UnregisterEventHotKey(k) }
            if let h { RemoveEventHandler(h) }
        }
    }

    private nonisolated let signature: OSType
    private nonisolated let id: UInt32
    private let logName: String
    private let handles = HandleBox()
    private var onPress: (() -> Void)?

    public init(signature: OSType, id: UInt32, logName: String) {
        self.signature = signature
        self.id = id
        self.logName = logName
    }

    deinit {
        handles.releaseAll()
    }

    public var isHeld: Bool { handles.isHeld }

    public func hold(onPress: @escaping () -> Void) -> Bool {
        guard !handles.isHeld else { return true }
        self.onPress = onPress
        if !handles.hasHandler {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let userData = Unmanaged.passUnretained(self).toOpaque()
            var handlerRef: EventHandlerRef?
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                               EventParamType(typeEventHotKeyID), nil,
                                               MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
                let holder = Unmanaged<EscHotkey>.fromOpaque(userData).takeUnretainedValue()
                guard status == noErr, hotKeyID.signature == holder.signature, hotKeyID.id == holder.id else {
                    return OSStatus(eventNotHandledErr)
                }
                MainActor.assumeIsolated { holder.onPress?() }
                return noErr
            }, 1, &spec, userData, &handlerRef)
            guard status == noErr else {
                PipLog.error("\(logName): InstallEventHandler failed status=\(status)")
                self.onPress = nil
                return false
            }
            handles.setHandler(handlerRef)
        }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: signature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            PipLog.error("\(logName): Esc hotkey registration failed status=\(status)")
            release()
            return false
        }
        handles.setHotKey(ref)
        return true
    }

    public func release() {
        handles.releaseAll()
        onPress = nil
    }
}
