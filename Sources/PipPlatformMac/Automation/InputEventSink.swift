import AppKit
import CoreGraphics
import Foundation
import PipCore

/// Mouse button targeted by synthetic pointer events.
public enum MouseButtonKind: String, Equatable, Sendable {
    case left
    case right
    case center
}

/// Normalized representation of an OS input event dispatched by `MacController`.
/// Used by `RecordingInputEventSink` to verify exact mouse, scroll, keyboard, and media dispatch in tests.
public enum DispatchedInputEvent: Equatable, Sendable {
    case mouseMove(CGPoint)
    case mouseClick(point: CGPoint, button: MouseButtonKind, clickCount: Int, modifiers: Set<Modifier>)
    case mouseDrag(from: CGPoint, to: CGPoint, steps: Int, modifiers: Set<Modifier>)
    case scroll(point: CGPoint?, deltaY: Int32, deltaX: Int32, isPixel: Bool)
    case keyPress(keyCode: CGKeyCode, modifiers: Set<Modifier>, keyDown: Bool)
    case unicodeText(String, keyDown: Bool)
    case mediaKey(Int32)
}

/// Abstraction over macOS HID event posting so automation pipelines can be verified without moving the live cursor.
@MainActor
public protocol InputEventSink: AnyObject {
    var eventMarker: Int64 { get }
    func postMouseMove(to point: CGPoint)
    func postMouseClickSync(at point: CGPoint, button: MouseButtonKind, modifiers: Set<Modifier>)
    func postMouseClick(at point: CGPoint, button: MouseButtonKind, clickCount: Int, modifiers: Set<Modifier>) async
    func postMouseDrag(from start: CGPoint, to end: CGPoint, steps: Int, modifiers: Set<Modifier>) async
    func postScroll(at point: CGPoint?, deltaY: Int32, deltaX: Int32, isPixel: Bool)
    func postKeyPress(keyCode: CGKeyCode, modifiers: Set<Modifier>, keyDown: Bool)
    func postUnicodeText(_ text: String, keyDown: Bool)
    func postMediaKey(_ keyType: Int32)
}

/// Production HID sink posting real `CGEvent`s stamped with `MacController.eventMarker`.
@MainActor
public final class CGHIDInputEventSink: InputEventSink {
    public let eventMarker: Int64
    private let source = CGEventSource(stateID: .hidSystemState)

    public init(eventMarker: Int64 = MacController.eventMarker) {
        self.eventMarker = eventMarker
    }

    private func post(_ event: CGEvent?) {
        guard let event else { return }
        event.setIntegerValueField(.eventSourceUserData, value: eventMarker)
        event.post(tap: .cghidEventTap)
    }

    private static func cgFlags(_ modifiers: Set<Modifier>) -> CGEventFlags {
        var f: CGEventFlags = []
        if modifiers.contains(.cmd) { f.insert(.maskCommand) }
        if modifiers.contains(.ctrl) { f.insert(.maskControl) }
        if modifiers.contains(.option) { f.insert(.maskAlternate) }
        if modifiers.contains(.shift) { f.insert(.maskShift) }
        return f
    }

    private static func cgMouseTypes(for button: MouseButtonKind) -> (down: CGEventType, up: CGEventType, cgButton: CGMouseButton) {
        switch button {
        case .left: return (.leftMouseDown, .leftMouseUp, .left)
        case .right: return (.rightMouseDown, .rightMouseUp, .right)
        case .center: return (.otherMouseDown, .otherMouseUp, .center)
        }
    }

    public func postMouseMove(to point: CGPoint) {
        post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left))
    }

    public func postMouseClickSync(at point: CGPoint, button: MouseButtonKind, modifiers: Set<Modifier>) {
        let (downType, upType, cgBtn) = Self.cgMouseTypes(for: button)
        let flags = Self.cgFlags(modifiers)
        post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: cgBtn))
        for type in [downType, upType] {
            let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: cgBtn)
            e?.flags = flags
            e?.setIntegerValueField(.mouseEventClickState, value: 1)
            post(e)
        }
    }

    public func postMouseClick(at point: CGPoint, button: MouseButtonKind, clickCount: Int, modifiers: Set<Modifier>) async {
        let clamped = min(max(clickCount, 1), 3)
        if clamped == 1 {
            postMouseClickSync(at: point, button: button, modifiers: modifiers)
            return
        }
        let (downType, upType, cgBtn) = Self.cgMouseTypes(for: button)
        let flags = Self.cgFlags(modifiers)
        post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: cgBtn))
        for clickNum in Int64(1)...Int64(clamped) {
            for type in [downType, upType] {
                let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: cgBtn)
                e?.flags = flags
                e?.setIntegerValueField(.mouseEventClickState, value: clickNum)
                post(e)
            }
            if clickNum < Int64(clamped) {
                try? await Task.sleep(for: .milliseconds(45))
            }
        }
    }

    public func postMouseDrag(from start: CGPoint, to end: CGPoint, steps: Int, modifiers: Set<Modifier>) async {
        let flags = Self.cgFlags(modifiers)
        post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: .left))
        let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left)
        down?.flags = flags
        post(down)
        let count = max(2, steps)
        for i in 1...count {
            if Task.isCancelled { break }
            let t = CGFloat(i) / CGFloat(count)
            let pt = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            let dragEv = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left)
            dragEv?.flags = flags
            post(dragEv)
            try? await Task.sleep(for: .milliseconds(16))
        }
        let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left)
        up?.flags = flags
        post(up)
    }

    public func postScroll(at point: CGPoint?, deltaY: Int32, deltaX: Int32, isPixel: Bool) {
        if let point {
            postMouseMove(to: point)
        }
        let units: CGScrollEventUnit = isPixel ? .pixel : .line
        post(CGEvent(scrollWheelEvent2Source: source, units: units, wheelCount: 2, wheel1: deltaY, wheel2: deltaX, wheel3: 0))
    }

    public func postKeyPress(keyCode: CGKeyCode, modifiers: Set<Modifier>, keyDown: Bool) {
        let e = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown)
        e?.flags = Self.cgFlags(modifiers)
        post(e)
    }

    public func postUnicodeText(_ text: String, keyDown: Bool) {
        let units = Array(text.utf16)
        let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown)
        e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        post(e)
    }

    public func postMediaKey(_ keyType: Int32) {
        for isDown in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: isDown ? 0xa00 : 0xb00)
            let data1 = Int((keyType << 16) | (isDown ? 0xa00 : 0xb00))
            if let ev = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags,
                                           timestamp: 0, windowNumber: 0, context: nil,
                                           subtype: 8, data1: data1, data2: -1),
               let cg = ev.cgEvent {
                post(cg)
            }
        }
    }
}

/// Deterministic test spy recording every synthetic input event without touching the host cursor or keyboard.
@MainActor
public final class RecordingInputEventSink: InputEventSink {
    public let eventMarker: Int64
    public private(set) var events: [DispatchedInputEvent] = []
    public private(set) var recordedMarkers: [Int64] = []

    public init(eventMarker: Int64 = MacController.eventMarker) {
        self.eventMarker = eventMarker
    }

    public func reset() {
        events.removeAll()
        recordedMarkers.removeAll()
    }

    private func record(_ event: DispatchedInputEvent) {
        events.append(event)
        recordedMarkers.append(eventMarker)
    }

    public func postMouseMove(to point: CGPoint) {
        record(.mouseMove(point))
    }

    public func postMouseClickSync(at point: CGPoint, button: MouseButtonKind, modifiers: Set<Modifier>) {
        record(.mouseClick(point: point, button: button, clickCount: 1, modifiers: modifiers))
    }

    public func postMouseClick(at point: CGPoint, button: MouseButtonKind, clickCount: Int, modifiers: Set<Modifier>) async {
        record(.mouseClick(point: point, button: button, clickCount: min(max(clickCount, 1), 3), modifiers: modifiers))
    }

    public func postMouseDrag(from start: CGPoint, to end: CGPoint, steps: Int, modifiers: Set<Modifier>) async {
        record(.mouseDrag(from: start, to: end, steps: max(2, steps), modifiers: modifiers))
    }

    public func postScroll(at point: CGPoint?, deltaY: Int32, deltaX: Int32, isPixel: Bool) {
        record(.scroll(point: point, deltaY: deltaY, deltaX: deltaX, isPixel: isPixel))
    }

    public func postKeyPress(keyCode: CGKeyCode, modifiers: Set<Modifier>, keyDown: Bool) {
        record(.keyPress(keyCode: keyCode, modifiers: modifiers, keyDown: keyDown))
    }

    public func postUnicodeText(_ text: String, keyDown: Bool) {
        record(.unicodeText(text, keyDown: keyDown))
    }

    public func postMediaKey(_ keyType: Int32) {
        record(.mediaKey(keyType))
    }
}
