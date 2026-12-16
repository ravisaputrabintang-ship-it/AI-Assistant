import AppKit
import ApplicationServices
import Carbon.HIToolbox
import PipCore
import PipEngine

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
            if ownEventReported { arm() }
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
                let r = await controller.enableAccessibilityAsync(pid: front.processIdentifier)
                PipLog.info("probe manualAX app=\(id) result=\(r.rawValue)")
            }
            let at = CGEvent(source: nil)?.location ?? .zero
            let secure = await controller.focusSecurityAsync()
            let len = await controller.labelAsync(at: at)?.count ?? 0
            let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-"
            PipLog.info("probe secure=\(secure) secureInput=\(IsSecureEventInputEnabled()) app=\(app) label=\(len)")
            try? await Task.sleep(for: .seconds(3))
        }
        watcher.stop()
        PipLog.info("probe done")
    }
}
