import AppKit
import PipCore
import PipEngine

/// Manual tool: `open -n build/Pip.app --args --control-probe`.
/// Logs (lines start with "probe"): whether Accessibility is granted; if so, starts the stop watcher, posts one
/// marked F19 key to prove Pip ignores its own events, then for 30 s logs every stop reason the watcher reports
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

        let watcher = StopWatcher()
        let controller = MacController()
        var ownEventReported = false
        var testingOwnEvent = true

        @discardableResult
        func arm() -> Bool {
            let ok = watcher.start { reason in
                if testingOwnEvent { ownEventReported = true }
                PipLog.info("probe stop reason=\(reason)")
                arm()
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
        } else {
            testingOwnEvent = false
            PipLog.info("probe own-event ignored=n/a (watcher not running)")
        }

        let end = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < end {
            let at = CGEvent(source: nil)?.location ?? .zero
            let secure = controller.focusedElementIsSecure()
            let len = controller.label(at: at)?.count ?? 0
            PipLog.info("probe secure=\(secure) label=\(len)")
            try? await Task.sleep(for: .seconds(3))
        }
        watcher.stop()
        PipLog.info("probe done")
    }
}
