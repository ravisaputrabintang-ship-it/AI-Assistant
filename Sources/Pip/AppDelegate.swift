import AppKit
import Carbon.HIToolbox
import PipCore
import PipEngine

/// Lets files that don't import PipEngine log errors.
enum PipLogBridge {
    static func error(_ message: String) { PipLog.error(message) }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = PipSettings()
    private var statusItem: NSStatusItem!
    private let statusLine = NSMenuItem(title: "Pip — starting", action: nil, keyEquivalent: "")
    private let debugItem = NSMenuItem(title: "Debug Mode", action: #selector(toggleDebug), keyEquivalent: "")
    private var hotkey: HotkeyManager!
    private var activeHotkey: HotkeyChoice?
    private var pressedAt: ContinuousClock.Instant?
    private let recorder = AudioRecorder()
    private var isRecording = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let settings = self.settings
        PipLog.debugEnabled = { settings.debugMode }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        PipLog.info("Pip \(version) started pid=\(getpid()) debug=\(settings.debugMode)")

        setUpStatusItem()
        hotkey = HotkeyManager(
            onPress: { [weak self] in self?.hotkeyDown() },
            onRelease: { [weak self] in self?.hotkeyUp() }
        )
        registerHotkey()

        if Permissions.microphone() == .granted {
            AudioRecorder.warmUp()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, let button = self.statusItem.button else { return }
            let frame = button.window?.frame ?? .zero
            PipLog.info("status item visible=\(self.statusItem.isVisible) image=\(button.image != nil) "
                        + "frame=(\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width))x\(Int(frame.height)))")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkey?.unregister()
        PipLog.info("Pip quitting")
        PipLog.flush()
    }

    // MARK: Hotkey

    private func registerHotkey() {
        let preferred = settings.hotkey
        let status = hotkey.register(preferred)
        PipLog.info("hotkey registered \(preferred.rawValue) status=\(status)")
        if status == noErr {
            activeHotkey = preferred
        } else {
            let fallback = HotkeyChoice.allCases.first { $0 != preferred }!
            let fallbackStatus = hotkey.register(fallback)
            PipLog.info("hotkey fallback \(fallback.rawValue) status=\(fallbackStatus)")
            activeHotkey = fallbackStatus == noErr ? fallback : nil
        }
        updateStatusLine(state: "idle")
    }

    private func hotkeyDown() {
        pressedAt = .now
        setIcon(active: true)
        PipLog.info("hotkey down")

        switch Permissions.microphone() {
        case .granted:
            startRecording()
        case .notAsked:
            // The system prompt appears now; this press doesn't record.
            updateStatusLine(state: "asking for microphone access")
            PipLog.info("microphone: asking for access")
            Permissions.requestMicrophone { granted in
                PipLog.info("microphone: access \(granted ? "granted" : "denied")")
                if granted { AudioRecorder.warmUp() }
            }
        case .denied:
            updateStatusLine(state: "microphone access is off")
            PipLog.error("microphone access denied: turn it on in System Settings → Privacy & Security → Microphone")
        }
    }

    private func hotkeyUp() {
        let held = pressedAt.map { ContinuousClock.now - $0 } ?? .zero
        pressedAt = nil
        setIcon(active: false)
        PipLog.info("hotkey up held=\(Self.ms(held))ms")
        guard isRecording else { return }
        isRecording = false
        updateStatusLine(state: "idle")

        let clip = recorder.stop()
        let verdict = AudioGate.verdict(clip)
        let trimmed = AudioMath.trimSilence(clip)
        PipLog.info(String(format: "clip %.2fs @%.0f Hz rms=%.4f trimmed=%.2fs verdict=%@",
                           clip.duration, clip.sampleRate, AudioMath.rms(clip.samples[...]),
                           trimmed.duration, verdict.rawValue))
        if settings.debugMode {
            let url = AppPaths.debugDir().appendingPathComponent("clip-\(Self.timestamp()).wav")
            do {
                try AudioFileIO.writeWAV(clip, to: url)
                PipLog.debug("saved \(url.path)")
            } catch {
                PipLog.error("could not save debug clip: \(error)")
            }
        }
    }

    private func startRecording() {
        let started = ContinuousClock.now
        do {
            try recorder.start()
            isRecording = true
            updateStatusLine(state: "listening")
            PipLog.info("recording started in \(Self.ms(ContinuousClock.now - started))ms")
        } catch {
            updateStatusLine(state: "microphone error")
            PipLog.error("recording failed to start: \(error)")
        }
    }

    private static func ms(_ d: Duration) -> Int {
        Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.string(from: Date())
    }

    // MARK: Menu bar

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        setIcon(active: false)

        let menu = NSMenu()
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        // New Chat gets its action in M9 (session memory). Without an action AppKit shows it disabled.
        menu.addItem(NSMenuItem(title: "New Chat", action: nil, keyEquivalent: ""))
        debugItem.target = self
        debugItem.state = settings.debugMode ? .on : .off
        menu.addItem(debugItem)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Pip", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem.menu = menu
    }

    private func setIcon(active: Bool) {
        let name = active ? "waveform.circle.fill" : "waveform"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Pip")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    private func updateStatusLine(state: String) {
        let key = activeHotkey?.displayName ?? "no hotkey (registration failed)"
        statusLine.title = "Pip — \(state) · hold \(key)"
    }

    @objc private func toggleDebug() {
        settings.debugMode.toggle()
        debugItem.state = settings.debugMode ? .on : .off
        PipLog.info("debug mode \(settings.debugMode ? "on" : "off")")
    }
}
