import AppKit
import ApplicationServices
import Carbon.HIToolbox
import PipCore
import PipEngine

/// Manual tool: `open -n build/Pip.app --args --control-probe`.
/// Logs (lines start with "probe"): whether Accessibility is granted; if so, starts the stop watcher, posts one
/// marked F19 key to prove Pip ignores its own events, then for 45 s logs every stop reason the watcher reports
/// (restarting it after each) and every 3 s whether the focused field is secure and the length (never the text)
/// of the label under the mouse. Then quits. If Accessibility is missing it shows the system prompt once and quits.
@MainActor
enum ControlProbe {
    static func run() async {
        let granted = Permissions.accessibilityGranted()
        PipLog.info("probe accessibility=\(granted)")
        guard granted else {
            Permissions.requestAccessibility()
            return
        }

        PipLog.info("probe listenAccess=\(CGPreflightListenEventAccess()) postAccess=\(CGPreflightPostEventAccess())")

        let watcher = StopWatcher()
        let controller = MacController()
        var ownEventReported = false
        var testingOwnEvent = true
        var testingUnmarked = false
        var unmarkedSeen = false

        @discardableResult
        func arm() -> Bool {
            let ok = watcher.start { reason in
                if testingOwnEvent { ownEventReported = true }
                if testingUnmarked, reason == "user-key" { unmarkedSeen = true }
                PipLog.info("probe stop reason=\(reason)")
                let again = arm()
                PipLog.info(again ? "probe rearm=true" : "probe rearm=false secureInput=\(IsSecureEventInputEnabled())")
            }
            if !ok { PipLog.error("probe watcher could not start (secure input on, or monitor failed)") }
            return ok
        }

        if arm() {
            controller.press(KeyCombo(key: "f19", modifiers: []))
            try? await Task.sleep(for: .seconds(1))
            testingOwnEvent = false
            PipLog.info("probe own-event ignored=\(!ownEventReported)")
            if ownEventReported { arm() }   // it fired once; re-arm for the user part
            // The marked press above proves nothing about whether NSEvent sees keys at all: post one unmarked.
            testingUnmarked = true
            for down in [true, false] {
                CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_F19), keyDown: down)?.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(for: .seconds(1))
            testingUnmarked = false
            PipLog.info("probe unmarked-key seen=\(unmarkedSeen)")
            arm()
        } else {
            testingOwnEvent = false
            PipLog.info("probe own-event ignored=n/a (watcher not running)")
        }

        var manualAXDone: Set<pid_t> = []
        let end = ContinuousClock.now + .seconds(45)
        while ContinuousClock.now < end {
            if let front = NSWorkspace.shared.frontmostApplication, let id = front.bundleIdentifier?.lowercased(),
               id == "com.google.chrome" || id.contains("chromium") || id.contains("electron")
                || id == "com.anthropic.claudefordesktop", manualAXDone.insert(front.processIdentifier).inserted {
                let r = controller.enableAccessibility(pid: front.processIdentifier)
                PipLog.info("probe manualAX app=\(id) result=\(r.rawValue)")
            }
            let at = CGEvent(source: nil)?.location ?? .zero
            let secure = controller.focusedElementIsSecure()
            let len = controller.label(at: at)?.count ?? 0
            let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-"
            PipLog.info("probe secure=\(secure) secureInput=\(IsSecureEventInputEnabled()) app=\(app) "
                        + "role=\(focusedRoles()) label=\(len) mouseRole=\(mouseRole(at: at))")
            try? await Task.sleep(for: .seconds(3))
        }
        watcher.stop()
        PipLog.info("probe done")
    }

    /// Role strings and error codes only, never values, titles or text.
    private static func attr(_ el: AXUIElement, _ name: String) -> String {
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, name as CFString, &v)
        if err == .success { return (v as? String) ?? "-" }
        return err == .noValue ? "-" : "err\(err.rawValue)"
    }

    private static func focusedRoles() -> String {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 1.0)
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &v)
        guard err == .success, let v, CFGetTypeID(v) == AXUIElementGetTypeID() else {
            return err == .success ? "-/-" : "err\(err.rawValue)"
        }
        let el = v as! AXUIElement
        return "\(attr(el, kAXRoleAttribute as String))/\(attr(el, kAXSubroleAttribute as String))"
    }

    private static func mouseRole(at p: CGPoint) -> String {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 1.0)
        var found: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(p.y), &found)
        guard err == .success, let found else { return "err\(err.rawValue)" }
        return attr(found, kAXRoleAttribute as String)
    }
}
