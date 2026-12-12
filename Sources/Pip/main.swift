import AppKit

// Menu-bar app: no Dock icon, no main window. Top-level code runs on the main thread.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.mainMenu = EditMenu.makeMainMenu()
    app.run()
}
