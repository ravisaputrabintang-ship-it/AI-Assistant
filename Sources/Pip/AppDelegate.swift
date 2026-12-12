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
    private let sttQueue = DispatchQueue(label: "local.pip.stt", qos: .userInitiated)
    private var recognizer: SpeechRecognizer?
    private let overlay = OverlayController()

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
        loadRecognizer()
        let recorder = self.recorder
        overlay.levelProvider = { recorder.level }
        if CommandLine.arguments.contains("--bubble-demo") { runBubbleDemo() }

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
            overlay.show(.message("Allow microphone access, then hold the keys again."), hideAfter: 5)
            PipLog.info("microphone: asking for access")
            Permissions.requestMicrophone { granted in
                PipLog.info("microphone: access \(granted ? "granted" : "denied")")
                if granted { AudioRecorder.warmUp() }
            }
        case .denied:
            updateStatusLine(state: "microphone access is off")
            overlay.show(.message("Microphone access is off. Turn it on in System Settings → Privacy & Security → Microphone."), hideAfter: 6)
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
        let trimmed = AudioMath.trimSilence(clip)
        let verdict = AudioGate.verdict(raw: clip, trimmed: trimmed)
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
        switch verdict {
        case .accept:
            transcribe(trimmed)
        case .tooShort:
            overlay.show(.message("Too short. Hold the keys while you talk."), hideAfter: 2.5)
        case .tooQuiet:
            overlay.show(.message("I didn't hear anything. Is the right microphone selected?"), hideAfter: 3)
        }
    }

    /// Development aid (`open build/Pip.app --args --bubble-demo`): steps the bubble through
    /// its states without the microphone, and logs where the window is.
    private func runBubbleDemo() {
        let steps: [(TimeInterval, BubblePhase)] = [
            (0.5, .listening),
            (3.0, .transcribing),
            (5.0, .heard(text: "Apa yang ada di layar saya sekarang?", language: "Indonesian")),
            (9.0, .heard(text: "今、私の画面には何が表示されていますか?", language: "Japanese")),
        ]
        for (delay, phase) in steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.overlay.show(phase)
                PipLog.info("bubble demo: \(phase) frame=\(self?.overlay.frameDescription ?? "-")")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 13) { [weak self] in
            self?.overlay.hide()
            PipLog.info("bubble demo: hidden visible=\(self?.overlay.isVisible ?? true)")
        }
    }

    // MARK: Speech-to-text

    /// Loads whisper off the main thread (0.7 s warm, up to ~9 s from a cold disk).
    private func loadRecognizer() {
        sttQueue.async { [weak self] in
            WhisperEngine.silenceLogs()
            let started = ContinuousClock.now
            do {
                let recognizer = try SpeechRecognizer()
                PipLog.info("whisper ready in \(Self.ms(ContinuousClock.now - started))ms")
                DispatchQueue.main.async { self?.recognizer = recognizer }
            } catch {
                PipLog.error("whisper failed to load: \(error)")
                DispatchQueue.main.async { self?.updateStatusLine(state: "speech model missing — run setup.sh") }
            }
        }
    }

    private func transcribe(_ clip: AudioClip) {
        guard let recognizer else {
            updateStatusLine(state: "still loading the speech model")
            overlay.show(.message("Still loading the speech model. Try again in a few seconds."), hideAfter: 3)
            PipLog.info("stt skipped: whisper not loaded yet")
            return
        }
        updateStatusLine(state: "transcribing")
        overlay.show(.transcribing)
        let preferred = settings.preferredLanguages
        let rms = AudioMath.rms(clip.samples[...])
        sttQueue.async { [weak self] in
            var phase = BubblePhase.message("Sorry, I didn't catch that.")
            do {
                if let t = try recognizer.recognize(clip, preferred: preferred) {
                    let top = t.topLanguages.map { "\($0.0)=\(String(format: "%.2f", $0.1))" }.joined(separator: " ")
                    if MadeUpPhraseFilter.isLikelyMadeUp(t.text, rms: rms) {
                        PipLog.info("stt dropped likely made-up phrase (rms=\(String(format: "%.4f", rms))) ms=\(t.ms)")
                        PipLog.debug("dropped transcript: \(t.text)")
                    } else {
                        PipLog.info("stt lang=\(t.language)\(t.overridden ? " (overridden)" : "") top=[\(top)] "
                                    + "chars=\(t.text.count) ms=\(t.ms)")
                        PipLog.debug("transcript: \(t.text)")
                        phase = .heard(text: t.text, language: LanguageInfo.englishName(for: t.language))
                    }
                } else {
                    PipLog.info("stt: no speech")
                }
            } catch {
                PipLog.error("stt failed: \(error)")
                phase = .message("Speech recognition failed. See ~/Library/Logs/Pip/pip.log.")
            }
            DispatchQueue.main.async {
                self?.updateStatusLine(state: "idle")
                if case .heard = phase {
                    self?.overlay.show(phase, hideAfter: 8)
                } else {
                    self?.overlay.show(phase, hideAfter: 3)
                }
            }
        }
    }

    private func startRecording() {
        let started = ContinuousClock.now
        do {
            try recorder.start()
            isRecording = true
            updateStatusLine(state: "listening")
            overlay.show(.listening)
            PipLog.info("recording started in \(Self.ms(ContinuousClock.now - started))ms")
        } catch {
            updateStatusLine(state: "microphone error")
            overlay.show(.message("Couldn't start the microphone. See ~/Library/Logs/Pip/pip.log."), hideAfter: 4)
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
