import AppKit
import ApplicationServices
import Carbon.HIToolbox
import PipCore
import PipServices

/// Posts marked keyboard/mouse events, coordinates off-main-thread Accessibility queries via `AccessibilityActor`,
/// and performs `changeCount`-safe capped clipboard operations.
/// Every posted event carries `eventMarker` so `StopWatcher` distinguishes Pip's events from the user's.
@MainActor
public final class MacController {
    public nonisolated static let eventMarker: Int64 = 0x5049_5043   // 'PIPC'
    /// Cap clipboard snapshot size (10 MB) so a huge image/video frame never stalls `@MainActor`.
    public nonisolated static let maxClipboardSnapshotBytes = 10 * 1024 * 1024

    public let accessibility = AccessibilityActor()
    public let sink: any InputEventSink

    public init(sink: any InputEventSink = CGHIDInputEventSink()) {
        self.sink = sink
    }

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
        m["f19"] = kVK_F19
        return m
    }()

    public nonisolated static func keyCode(for key: String) -> CGKeyCode? {
        keyCodes[key].map { CGKeyCode($0) }
    }

    // MARK: Posting Input Events (via injectable `InputEventSink`)

    public func press(_ c: KeyCombo) {
        guard let code = Self.keyCode(for: c.key) else { return }
        sink.postKeyPress(keyCode: code, modifiers: c.modifiers, keyDown: true)
        sink.postKeyPress(keyCode: code, modifiers: c.modifiers, keyDown: false)
    }

    /// Presses a sequence of shortcuts (e.g. `cmd+a` then `delete`) with a brief settle gap between chords.
    public func pressSequence(_ combos: [KeyCombo], gapMs: Int = 35) async {
        for (idx, combo) in combos.enumerated() {
            if Task.isCancelled { return }
            press(combo)
            if idx + 1 < combos.count, gapMs > 0 {
                try? await Task.sleep(for: .milliseconds(gapMs))
            }
        }
    }

    public func postMediaKey(_ keyType: Int32) {
        sink.postMediaKey(keyType)
    }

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
                    sink.postUnicodeText(piece, keyDown: true)
                    sink.postUnicodeText(piece, keyDown: false)
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
    }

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

    /// Clipboard paste with `changeCount` verification so a user copy during the settle window is never overwritten.
    public func paste(_ text: String, pasteboard pb: NSPasteboard = .general, settleMs: Int = 280) async {
        let saved = Self.snapshot(pb, maxTotalBytes: Self.maxClipboardSnapshotBytes)
        pb.clearContents()
        pb.setString(text, forType: .string)
        let pipChangeCount = pb.changeCount
        press(KeyCombo(key: "v", modifiers: [.cmd]))
        await Self.sleepIgnoringCancellation(for: .milliseconds(settleMs))
        if pb.changeCount == pipChangeCount {
            Self.restore(saved, to: pb)
        }
    }

    public nonisolated static func sleepIgnoringCancellation(for duration: Duration) async {
        await Task.detached { try? await Task.sleep(for: duration) }.value
    }

    public func moveMouse(to p: CGPoint) {
        sink.postMouseMove(to: p)
    }

    public func click(at p: CGPoint) {
        sink.postMouseClickSync(at: p, button: .left, modifiers: [])
    }

    public func click(at p: CGPoint,
                      button: MouseButtonKind,
                      clickCount: Int = 1,
                      modifiers: Set<Modifier> = []) async {
        await sink.postMouseClick(at: p, button: button, clickCount: clickCount, modifiers: modifiers)
    }

    public func doubleClick(at p: CGPoint, modifiers: Set<Modifier> = []) async {
        await sink.postMouseClick(at: p, button: .left, clickCount: 2, modifiers: modifiers)
    }

    public func rightClick(at p: CGPoint) {
        sink.postMouseClickSync(at: p, button: .right, modifiers: [])
    }

    public func rightClick(at p: CGPoint, modifiers: Set<Modifier>) {
        sink.postMouseClickSync(at: p, button: .right, modifiers: modifiers)
    }

    public func drag(from start: CGPoint, to end: CGPoint, modifiers: Set<Modifier> = [], steps: Int = 10) async {
        await sink.postMouseDrag(from: start, to: end, steps: steps, modifiers: modifiers)
    }

    public func scroll(_ d: ScrollDirection, _ amount: Int, at point: CGPoint? = nil, isPixel: Bool = false) {
        let n = Int32(clamping: amount)
        var v: Int32 = 0, h: Int32 = 0
        switch d {
        case .up: v = n
        case .down: v = -n
        case .left: h = n
        case .right: h = -n
        }
        sink.postScroll(at: point, deltaY: v, deltaX: h, isPixel: isPixel)
    }

    // MARK: Off-Main-Thread Accessibility Wrappers

    public nonisolated static func secureDecision(secureInputOn: Bool, focusError: AXError,
                                                  roleError: AXError, role: String?,
                                                  subroleError: AXError, subrole: String?) -> FocusSecurity {
        AccessibilityActor.secureDecision(secureInputOn: secureInputOn, focusError: focusError,
                                          roleError: roleError, role: role,
                                          subroleError: subroleError, subrole: subrole)
    }

    public func focusSecurityAsync() async -> FocusSecurity {
        await accessibility.focusSecurity()
    }

    @discardableResult
    public func enableAccessibilityAsync(pid: pid_t) async -> AXError {
        await accessibility.enableAccessibility(pid: pid)
    }

    public func labelAsync(at p: CGPoint) async -> String? {
        await accessibility.label(at: p)
    }

    public func frontWindowCenterAsync(pid: pid_t) async -> CGPoint? {
        await accessibility.frontWindowInfo(pid: pid).center
    }

    // MARK: Clipboard

    public nonisolated static func snapshot(_ pb: NSPasteboard, maxTotalBytes: Int = Int.max) -> [[NSPasteboard.PasteboardType: Data]] {
        var total = 0
        return (pb.pasteboardItems ?? []).map { item in
            var d: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types {
                if let data = item.data(forType: t) {
                    if total + data.count > maxTotalBytes { continue }
                    total += data.count
                    d[t] = data
                }
            }
            return d
        }
    }

    public nonisolated static func restore(_ items: [[NSPasteboard.PasteboardType: Data]], to pb: NSPasteboard) {
        pb.clearContents()
        let objects: [NSPasteboardItem] = items.compactMap { d in
            guard !d.isEmpty else { return nil }
            let item = NSPasteboardItem()
            for (t, data) in d { item.setData(data, forType: t) }
            return item
        }
        if !objects.isEmpty { pb.writeObjects(objects) }
    }

    public nonisolated static func snapshotClipboard() -> [[NSPasteboard.PasteboardType: Data]] {
        snapshot(.general, maxTotalBytes: maxClipboardSnapshotBytes)
    }

    public nonisolated static func restoreClipboard(_ items: [[NSPasteboard.PasteboardType: Data]]) {
        restore(items, to: .general)
    }
}
