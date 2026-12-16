import AppKit
import PipUI

// Menu-bar app: starts as `.accessory` (no Dock icon), dynamically elevates to `.regular` when Control Center opens.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.mainMenu = EditMenu.makeMainMenu()
    app.run()
}
