import AppKit
import ApplicationServices
import Carbon.HIToolbox
import PipCore

/// Posts key and mouse events, reads the Accessibility tree, and snapshots the clipboard.
/// Every posted event carries `eventMarker` so the stop watcher can tell Pip's events from the user's.
/// Never logs typed or pasted text.
@MainActor
public final class MacController {
    public static let eventMarker: Int64 = 0x5049_5043   // 'PIPC'

    public init() {}

    private let source = CGEventSource(stateID: .hidSystemState)

    // MARK: Key codes

    private nonisolated static let keyCodes: [String: Int] = {
        var m: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
            "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
            "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
            "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
            "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
            "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "return": kVK_Return, "tab": kVK_Tab, "escape": kVK_Escape, "delete": kVK_Delete,
            "forwarddelete": kVK_ForwardDelete, "space": kVK_Space,
            "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
            "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
            "/": kVK_ANSI_Slash, "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave,
        ]
        m["f19"] = kVK_F19   // not a model-allowed key: only the --control-probe marker test posts it
        return m
    }()

    public nonisolated static func keyCode(for key: String) -> CGKeyCode? {
        keyCodes[key].map { CGKeyCode($0) }
    }

    private static func flags(_ modifiers: Set<Modifier>) -> CGEventFlags {
        var f: CGEventFlags = []
        if modifiers.contains(.cmd) { f.insert(.maskCommand) }
        if modifiers.contains(.ctrl) { f.insert(.maskControl) }
        if modifiers.contains(.option) { f.insert(.maskAlternate) }
        if modifiers.contains(.shift) { f.insert(.maskShift) }
        return f
    }

    // MARK: Posting

    private func post(_ event: CGEvent?) {
        guard let event else { return }
        event.setIntegerValueField(.eventSourceUserData, value: Self.eventMarker)
        event.post(tap: .cghidEventTap)
    }

    /// One key press (down then up) with the combo's modifiers held as event flags.
    public func press(_ c: KeyCombo) {
        guard let code = Self.keyCode(for: c.key) else { return }
        let flags = Self.flags(c.modifiers)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            e?.flags = flags
            post(e)
        }
    }

    /// Types text; line breaks and tabs become Return and Tab presses. Text goes out as Unicode strings of
    /// at most 20 UTF-16 units, 10 ms apart. Async so the main thread stays free for the stop watcher;
    /// stops early if the task is cancelled.
    public func type(_ text: String) async {
        for chunk in ControlText.typingChunks(text) {
            if Task.isCancelled { return }
            switch chunk {
            case .key(let name):
                press(KeyCombo(key: name, modifiers: []))
                try? await Task.sleep(for: .milliseconds(10))
            case .text(let s):
                for piece in Self.pieces(s, maxUnits: 20) {
                    if Task.isCancelled { return }
                    let units = Array(piece.utf16)
                    for down in [true, false] {
                        let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                        e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                        post(e)
                    }
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
    }

    /// Splits at character boundaries so no piece is over `maxUnits` UTF-16 units (a lone longer character is split anyway).
    nonisolated static func pieces(_ s: String, maxUnits: Int) -> [String] {
        var out: [String] = []
        var cur = ""
        var curUnits = 0
        for ch in s {
            let n = ch.utf16.count
            if curUnits + n > maxUnits, !cur.isEmpty { out.append(cur); cur = ""; curUnits = 0 }
            if n > maxUnits {
                var u = Array(String(ch).utf16)
                while !u.isEmpty {
                    let head = u.prefix(maxUnits); u.removeFirst(head.count)
                    out.append(String(decoding: head, as: UTF16.self))
                }
                continue
            }
            cur.append(ch); curUnits += n
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    /// Clipboard paste: snapshot, set the string, cmd+v, wait 500 ms, restore the snapshot.
    /// The wait can't be cut short by a stop (R16): restoring before the app has read Pip's text could make
    /// ⌘V paste the user's own clipboard into the document. A stopped run ends right after the restore.
    public func paste(_ text: String) async {
        let pb = NSPasteboard.general
        let saved = Self.snapshotClipboard()
        pb.clearContents()
        pb.setString(text, forType: .string)
        press(KeyCombo(key: "v", modifiers: [.cmd]))
        await Self.sleepIgnoringCancellation(for: .milliseconds(500))
        Self.restoreClipboard(saved)
    }

    /// Sleeps the full `duration` even when the calling task is cancelled: the sleep runs in a detached task,
    /// which doesn't inherit the caller's cancellation, and awaiting its value waits it out.
    public nonisolated static func sleepIgnoringCancellation(for duration: Duration) async {
        await Task.detached { try? await Task.sleep(for: duration) }.value
    }

    /// Mouse move, left down, left up at a global top-left point.
    public func click(at p: CGPoint) {
        post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
            e?.setIntegerValueField(.mouseEventClickState, value: 1)
            post(e)
        }
    }

    /// Scrolls by `amount` lines. Up/left are positive wheel values (content moves down/right).
    public func scroll(_ d: ScrollDirection, _ amount: Int) {
        let n = Int32(clamping: amount)
        var v: Int32 = 0, h: Int32 = 0
        switch d {
        case .up: v = n
        case .down: v = -n
        case .left: h = n
        case .right: h = -n
        }
        post(CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: v, wheel2: h, wheel3: 0))
    }

    // MARK: Accessibility

    private static func string(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    private static func isSecure(_ el: AXUIElement) -> Bool {
        string(el, kAXRoleAttribute as String) == "AXSecureTextField"
            || string(el, kAXSubroleAttribute as String) == "AXSecureTextField"
    }

    /// The system-wide element with a 1 s messaging timeout (the default is 6 s, on the main thread).
    private static func systemWide() -> AXUIElement {
        let el = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(el, 1.0)
        return el
    }

    /// The decision behind `focusSecurity()`, pure so it can be checked.
    /// - `.passwordField`: Accessibility positively shows a secure field (role or subrole AXSecureTextField);
    /// - `.secureInputOn`: otherwise, secure event input is on (browsers and NSSecureTextField turn it on for
    ///   password fields, also when their AX tree is hidden, and Chrome keeps it on while a password box
    ///   stays selected, even in the background);
    /// - `.unknown`: otherwise, a read failed in a way that fails closed (the focused element with anything but
    ///   `.noValue`, its role, or its subrole with anything but `.noValue` / `.attributeUnsupported`,
    ///   which mean "no subrole");
    /// - `.notSecure`: otherwise. Nothing focused (`.noValue`) is not secure.
    public nonisolated static func secureDecision(secureInputOn: Bool, focusError: AXError,
                                                  roleError: AXError, role: String?,
                                                  subroleError: AXError, subrole: String?) -> FocusSecurity {
        let secureRole = "AXSecureTextField"
        if focusError == .success {
            if roleError == .success, role == secureRole { return .passwordField }
            if subroleError == .success, subrole == secureRole { return .passwordField }
        }
        if secureInputOn { return .secureInputOn }
        if focusError == .noValue { return .notSecure }
        guard focusError == .success else { return .unknown }
        guard roleError == .success else { return .unknown }
        if subroleError == .noValue || subroleError == .attributeUnsupported { return .notSecure }
        guard subroleError == .success else { return .unknown }
        return .notSecure
    }

    /// Whether typing now could land in a password field, and which kind of evidence says so. Fails closed
    /// (see `secureDecision`).
    public func focusSecurity() -> FocusSecurity {
        let secureInput = IsSecureEventInputEnabled()
        var v: CFTypeRef?
        var focusErr = AXUIElementCopyAttributeValue(Self.systemWide(), kAXFocusedUIElementAttribute as CFString, &v)
        if focusErr == .success, v == nil || CFGetTypeID(v!) != AXUIElementGetTypeID() { focusErr = .failure }
        var role: CFTypeRef?, sub: CFTypeRef?
        var roleErr = AXError.success, subErr = AXError.success
        if focusErr == .success, let v {
            let el = v as! AXUIElement
            roleErr = AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
            subErr = AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &sub)
        }
        return Self.secureDecision(secureInputOn: secureInput, focusError: focusErr,
                                   roleError: roleErr, role: role as? String,
                                   subroleError: subErr, subrole: sub as? String)
    }

    /// Asks an Electron/Chromium app to expose its accessibility tree (`AXManualAccessibility`). Returns the AXError.
    @discardableResult
    public func enableAccessibility(pid: pid_t) -> AXError {
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    /// Title, description, help and string value (≤ 100 chars) of the element at a global top-left point,
    /// joined with " | "; if all are empty, tries up to 2 parents. Secure fields contribute no value.
    public func label(at p: CGPoint) -> String? {
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(Self.systemWide(), Float(p.x), Float(p.y), &found) == .success,
              var el = found else { return nil }
        for level in 0...2 {
            var parts: [String] = []
            for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
                if let s = Self.string(el, attr as String), !s.isEmpty { parts.append(s) }
            }
            if !Self.isSecure(el), let s = Self.string(el, kAXValueAttribute as String), !s.isEmpty {
                parts.append(String(s.prefix(100)))
            }
            if !parts.isEmpty { return parts.joined(separator: " | ") }
            guard level < 2 else { break }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            el = parent as! AXUIElement
        }
        return nil
    }

    /// Center of the frontmost on-screen normal-layer window of `pid` (global top-left points).
    public func frontWindowCenter(pid: pid_t) -> CGPoint? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? Int32) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: dict as CFDictionary) else { continue }
            return CGPoint(x: r.midX, y: r.midY)
        }
        return nil
    }

    // MARK: Clipboard

    public nonisolated static func snapshot(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pb.pasteboardItems ?? []).map { item in
            var d: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types { if let data = item.data(forType: t) { d[t] = data } }
            return d
        }
    }

    public nonisolated static func restore(_ items: [[NSPasteboard.PasteboardType: Data]], to pb: NSPasteboard) {
        pb.clearContents()
        let objects: [NSPasteboardItem] = items.map { d in
            let item = NSPasteboardItem()
            for (t, data) in d { item.setData(data, forType: t) }
            return item
        }
        if !objects.isEmpty { pb.writeObjects(objects) }
    }

    public nonisolated static func snapshotClipboard() -> [[NSPasteboard.PasteboardType: Data]] { snapshot(.general) }
    public nonisolated static func restoreClipboard(_ items: [[NSPasteboard.PasteboardType: Data]]) { restore(items, to: .general) }
}
