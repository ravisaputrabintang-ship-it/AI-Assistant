import AppKit
import Carbon.HIToolbox
import PipCore
import PipEngine

/// Lets files that don't import PipEngine log errors.
enum PipLogBridge {
    static func error(_ message: String) { PipLog.error(message) }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = PipSettings()
    private var statusItem: NSStatusItem!
    private let statusLine = NSMenuItem(title: "Pip — starting", action: nil, keyEquivalent: "")
    private let debugItem = NSMenuItem(title: "Debug Mode", action: #selector(toggleDebug), keyEquivalent: "")
    private let internetItem = NSMenuItem(title: "Allow Internet", action: #selector(toggleInternet), keyEquivalent: "")
    private let keyItem = NSMenuItem(title: "Gemini API Key…", action: #selector(showKeyWindow), keyEquivalent: "")
    let keyStore = GeminiKeyStore()
    private var lastState = "starting"
    private var hotkey: HotkeyManager!
    private var activeHotkey: HotkeyChoice?
    private var pressedAt: ContinuousClock.Instant?
    private let recorder = AudioRecorder()
    private var isRecording = false
    private let sttQueue = DispatchQueue(label: "local.pip.stt", qos: .userInitiated)
    private var recognizer: SpeechRecognizer?
    private let overlay = OverlayController()
    private let ollama = OllamaClient()
    private let speaker = Speaker()
    private var answerTask: Task<Void, Never>?
    private var releasedAt: ContinuousClock.Instant?
    private var isTranscribing = false
    private var firstAudioLogged = false
    private var captureTask: Task<Screenshot?, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var askedForScreen = false
    private var openedScreenSettings = false
    /// Session memory (the last few turns, text only); New Chat or 10 idle minutes clear it.
    private var history = ChatHistory()

    // MARK: Control (doing a plan on screen)

    /// The app in front when the hotkey went down (never Pip): where a plan for that question acts.
    private var questionTarget: NSRunningApplication?
    /// The run in progress, nil when none.
    private var controlSession: ControlSession?
    /// When the last run ended: a hotkey press that the stop watcher already took as "the user acted"
    /// arrives here just after, and must not start listening.
    private var controlEndedAt: ContinuousClock.Instant?
    /// The plan panel, and a run's "Pip needs your OK" panel.
    private let controlPanel = ApprovalPanelController()
    private let macController = MacController()
    private let stopWatcher = StopWatcher()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let settings = self.settings
        PipLog.debugEnabled = { settings.debugMode }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        PipLog.info("Pip \(version) started pid=\(getpid()) debug=\(settings.debugMode)")

        if CommandLine.arguments.contains("--gemini-selftest") {
            // Manual tool: no status item, hotkey, overlay, warm-up or microphone. Runs, logs, quits.
            let keyStore = self.keyStore
            Task { @MainActor in
                await GeminiSelfTest.run(settings: settings, keyStore: keyStore)
                PipLog.flush()
                NSApp.terminate(nil)
            }
            return
        }

        if CommandLine.arguments.contains("--control-selftest") {
            // Manual tool (click-accuracy gate): same shape as --gemini-selftest. Runs, logs, quits.
            let keyStore = self.keyStore
            Task { @MainActor in
                await ControlSelfTest.run(settings: settings, keyStore: keyStore)
                PipLog.flush()
                NSApp.terminate(nil)
            }
            return
        }

        if CommandLine.arguments.contains("--control-probe") {
            // Manual tool (Accessibility / stop-watcher probe): same shape as --control-selftest. Runs, logs, quits.
            Task { @MainActor in
                await ControlProbe.run()
                PipLog.flush()
                NSApp.terminate(nil)
            }
            return
        }

        if let i = CommandLine.arguments.firstIndex(of: "--panel-demo"), i + 1 < CommandLine.arguments.count {
            // Manual tool (approval panel look): renders the plan form to a PNG, shows the real panel 15 s, quits.
            let path = CommandLine.arguments[i + 1]
            Task { @MainActor [self] in await runPanelDemo(path: path) }
            return
        }

        // Watches the network path only (sends nothing); each question's brain choice reads it. Its first
        // report (at once) also decides whether the local model is loaded at launch.
        network.start { [weak self] up in
            Task { @MainActor [weak self] in
                if !up { self?.controlSession?.stop("offline") }   // no local fallback during a run
                self?.syncLocalModel(up ? "network up" : "network down")
            }
        }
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
        speaker.onFirstAudio = { [weak self] in
            // Once per answer: the speech queue can run dry between sentences and start again.
            guard let self, let t = self.releasedAt, !self.firstAudioLogged else { return }
            self.firstAudioLogged = true
            PipLog.info("latency release→first_audio=\(Self.ms(ContinuousClock.now - t))ms")
        }
        speaker.onFinished = { [weak self] in
            guard let self, self.answerTask == nil, !self.isRecording,
                  self.controlSession?.isRunning != true else { return }   // keep the working bubble
            self.overlay.show(self.lastAnswerPhase ?? .message(""), hideAfter: 4)
        }
        let recorder = self.recorder
        overlay.levelProvider = { recorder.level }
        if CommandLine.arguments.contains("--bubble-demo") { runBubbleDemo() }
        if let i = CommandLine.arguments.firstIndex(of: "--replay"), i + 1 < CommandLine.arguments.count {
            runReplay(path: CommandLine.arguments[i + 1])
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
        // During a run the hotkey only stops it; the next press works as usual.
        if let session = controlSession, session.isRunning {
            PipLog.info("hotkey down: stopping the control run")
            session.stop("hotkey")
            return
        }
        if let ended = controlEndedAt, ContinuousClock.now - ended < .milliseconds(500) {
            PipLog.info("hotkey down: just stopped the control run, not listening")
            return
        }
        if controlPanel.isShowing {
            PipLog.info("hotkey down: plan cancelled")
            controlPanel.close()
        }
        // Never Pip itself, and never an app from an earlier question.
        let front = NSWorkspace.shared.frontmostApplication
        questionTarget = front?.processIdentifier == getpid() ? nil : front
        pressedAt = .now
        setIcon(active: true)
        PipLog.info("hotkey down")
        interruptAnswer()

        switch Permissions.microphone() {
        case .granted:
            startRecording()
            startCaptureAndWake()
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
        releasedAt = .now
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

    private let demoPanel = ApprovalPanelController()

    /// Development aid (`open -n build/Pip.app --args --panel-demo <png path>`).
    @MainActor private func runPanelDemo(path: String) async {
        let title = "Monthly budget template"
        let steps = ["Open the Monthly budget template in Google Sheets",
                     "Type the income and rent rows into column A",
                     "Fill in the totals with a formula",
                     "Check the numbers add up"]
        let note = "Nothing happens until you click Do it. Esc stops at any time."
        PipLog.info("panel-demo render=\(ApprovalPanelController.renderPNG(title: title, lines: steps, note: note, to: path))")
        let result = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            demoPanel.show(title: title, lines: steps, note: note, timeout: 15) { c.resume(returning: $0) }
        }
        PipLog.info("panel-demo result=\(result)")
        PipLog.flush()
        NSApp.terminate(nil)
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
        isTranscribing = true
        let preferred = settings.preferredLanguages
        let home = LanguageCheck.homeLanguage(systemLanguages: Locale.preferredLanguages, preferred: preferred)
        let rms = AudioMath.rms(clip.samples[...])
        sttQueue.async { [weak self] in
            var phase = BubblePhase.message("Sorry, I didn't catch that.")
            var heard: Transcript?
            do {
                if let t = try recognizer.recognize(clip, preferred: preferred, home: home) {
                    let top = t.topLanguages.map { "\($0.0)=\(String(format: "%.2f", $0.1))" }.joined(separator: " ")
                    if MadeUpPhraseFilter.isNonSpeech(t.text) {
                        PipLog.info("stt dropped non-speech caption chars=\(t.text.count) ms=\(t.ms)")
                        PipLog.debug("dropped transcript: \(t.text)")
                    } else if MadeUpPhraseFilter.isLikelyMadeUp(t.text, rms: rms) {
                        PipLog.info("stt dropped likely made-up phrase (rms=\(String(format: "%.4f", rms))) ms=\(t.ms)")
                        PipLog.debug("dropped transcript: \(t.text)")
                    } else {
                        PipLog.info("stt lang=\(t.language)\(t.overridden ? " (overridden\(t.reason.map { ": " + $0 } ?? ""))" : "") top=[\(top)] "
                                    + "chars=\(t.text.count) conf=\(t.confidence.map { String(format: "%.2f", $0) } ?? "-") ms=\(t.ms)")
                        PipLog.debug("transcript: \(t.text)")
                        phase = .heard(text: t.text, language: LanguageInfo.englishName(for: t.language))
                        heard = t
                    }
                } else {
                    PipLog.info("stt: no speech")
                }
            } catch {
                PipLog.error("stt failed: \(error)")
                phase = .message("Speech recognition failed. See ~/Library/Logs/Pip/pip.log.")
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isTranscribing = false
                if let t = self.releasedAt { PipLog.info("latency release→stt_done=\(Self.ms(ContinuousClock.now - t))ms") }
                if let heard {
                    self.answer(heard)
                } else {
                    self.updateStatusLine(state: "idle")
                    self.overlay.show(phase, hideAfter: 3)
                }
            }
        }
    }

    // MARK: Answer

    private var lastAnswerPhase: BubblePhase?
    /// Picks Gemini or the local model for each question and remembers Gemini failures for back-off.
    private var chooser = BrainChooser()
    /// The latest question's answer, so switching the internet off can stop an online one. Set by each
    /// question, nil once interrupted; all speech comes from it (stale answers are cancelled first).
    private var currentAnswer: StreamedAnswer?
    private let network = NetworkWatcher()
    /// Ephemeral: no cookies or cache from Gemini requests are kept on disk.
    private let geminiSession = URLSession(configuration: .ephemeral)

    /// Whether the local model should be in memory: only while it may answer (frees ~2.7 GB while online).
    private var keeper = LocalModelKeeper()

    /// Loads the local model when it would answer the next question and unloads it while Gemini would.
    /// Called when the network, the Allow Internet switch, the key or Gemini's back-off changes, and at key press.
    private func syncLocalModel(_ why: String) {
        guard let action = keeper.update(for: chooseBrain()) else { return }
        switch action {
        case .load:
            PipLog.info("local model load (\(why))")
            warmModel()
        case .unload:
            let client = ollama, model = settings.model
            Task { @MainActor [weak self] in
                do {
                    try await client.unload(model: model)
                    PipLog.info("local model unloaded (\(why))")
                } catch {
                    PipLog.error("local model unload failed: \((error as? OllamaError)?.userMessage ?? "\(error)")")
                    self?.keeper.markUnknown()
                }
            }
        }
    }

    /// Loads the model into memory, so the first local question isn't a cold start (~11 s).
    private func warmModel() {
        let client = ollama, model = settings.model
        Task { @MainActor [weak self] in
            guard await client.isRunning() else {
                PipLog.error("Ollama isn't running; the local model isn't loaded")
                self?.keeper.markUnknown()
                return
            }
            let started = ContinuousClock.now
            var options = ChatOptions(num_predict: 1)
            options.temperature = 0
            let request = ChatRequest(model: model, messages: [ChatMessage(role: "user", content: "hi")], options: options)
            do {
                for try await _ in client.chat(request) {}
                PipLog.info("model \(model) warm in \(Self.ms(ContinuousClock.now - started))ms")
            } catch let e as OllamaError {
                PipLog.error("model warm-up failed: \(e.userMessage)")
                self?.keeper.markUnknown()
            } catch {
                PipLog.error("model warm-up failed: \(error)")
                self?.keeper.markUnknown()
            }
        }
    }

    /// Called at key press, while the user talks:
    /// - wakes whisper (macOS swaps both models out when Pip sits idle on this 8 GB Mac; without this,
    ///   speech-to-text took 8.8 s instead of 2.8 s and the first word 7.1 s instead of 0.7 s);
    /// - captures the display under the cursor (kept in memory; sent only if the question needs it);
    /// - warms the model with the text-only system prompt (the common case).
    /// The image is not sent ahead: on this Mac it costs 8–13 s of model time that can't be cancelled,
    /// so a speculative send would delay every plain question too (measured 2026-12-12).
    private func startCaptureAndWake() {
        if let recognizer {
            sttQueue.async { PipLog.info("whisper wake \(recognizer.wake())ms") }
        }
        let client = ollama, model = settings.model
        // The local model is warmed only when it would answer; while online it stays unloaded.
        let brain = chooseBrain()
        let localMayAnswer = brain != .online
        if localMayAnswer {
            _ = keeper.update(for: brain)   // the prewarm below loads it
        } else {
            syncLocalModel("online")
        }
        func startPrewarm() {
            prewarmTask = localMayAnswer ? Task { await Self.prewarm(client: client, model: model, image: nil) } : nil
        }
        guard Permissions.screenRecordingGranted() else {
            PipLog.info("screen recording not granted; this answer can't see the screen")
            if !askedForScreen {
                askedForScreen = true
                Permissions.requestScreenRecording()
            }
            captureTask = nil
            startPrewarm()
            return
        }
        startPrewarm()
        let debugDir: URL? = settings.debugMode ? AppPaths.debugDir() : nil
        let bundleID = Bundle.main.bundleIdentifier ?? "local.pip.Pip"
        let capture = Task<Screenshot?, Never> {
            do {
                let shot = try await ScreenCapturer.captureDisplayUnderCursor(excludingBundleID: bundleID, debugDir: debugDir)
                PipLog.info("capture \(shot.pixelWidth)x\(shot.pixelHeight) display=\(shot.displayID) \(shot.ms)ms")
                return shot
            } catch {
                PipLog.error("capture failed: \(error)")
                return nil
            }
        }
        captureTask = capture
    }

    /// One-token request with the same system prompt (and image) the question will use.
    nonisolated private static func prewarm(client: OllamaClient, model: String, image: String?) async {
        var warm = PromptBuilder.messages(history: [], userText: "", languageName: "English",
                                          imageBase64: image, placement: .afterImage)
        warm[warm.count - 1].content = ""
        let started = ContinuousClock.now
        do {
            for try await _ in client.chat(ChatRequest(model: model, messages: warm, options: ChatOptions(num_predict: 1))) {}
            PipLog.info("model prewarm (screen=\(image != nil ? "yes" : "no")) \(ms(ContinuousClock.now - started))ms")
        } catch {
            PipLog.info("model prewarm failed: \((error as? OllamaError)?.userMessage ?? "\(error)")")
        }
    }

    /// Development aid (`open build/Pip.app --args --replay clip.wav`): plays a saved recording
    /// through the whole pipeline 5 times (or `--runs N`), as if the keys were held for the clip's length,
    /// so latency can be measured without a person. Speaks the answers aloud.
    /// `--replay a.wav[,b.wav…] [--runs N]`: plays the clips in order, N times, through the whole
    /// pipeline (with session memory, so follow-up questions can be tested).
    private func runReplay(path: String) {
        Task { @MainActor [weak self] in
            let paths = path.split(separator: ",").map(String.init)
            var clips: [(String, AudioClip)] = []
            for p in paths {
                guard let clip = try? AudioFileIO.load(URL(fileURLWithPath: p)) else {
                    PipLog.error("replay: can't read \(p)"); return
                }
                clips.append(((p as NSString).lastPathComponent, clip))
            }
            while self?.recognizer == nil { try? await Task.sleep(for: .milliseconds(200)) }
            try? await Task.sleep(for: .seconds(8))   // let the launch warm-up finish
            let args = CommandLine.arguments
            let runs = args.firstIndex(of: "--runs").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 5
            for run in 1...runs {
              for (name, clip) in clips {
                guard let self else { return }
                PipLog.info("replay run \(run) \(name)")
                self.interruptAnswer()
                self.startCaptureAndWake()
                try? await Task.sleep(for: .seconds(clip.duration))
                self.releasedAt = .now
                self.transcribe(AudioMath.trimSilence(clip))
                while self.answerTask != nil || self.speaker.isSpeaking || self.isTranscribing {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                try? await Task.sleep(for: .seconds(2))
              }
            }
            PipLog.info("replay done")
        }
    }

    /// Streams the reply into the bubble and speaks it sentence by sentence: from Gemini when the brain
    /// chooser says online, else (or when Gemini fails before any text) from the local model.
    /// Sends the screenshot taken at key press only if the question needs it (ScreenRouter, the
    /// user's choice); the language goes after the question (.afterImage, M5).
    private func answer(_ t: Transcript) {
        let language = LanguageInfo.englishName(for: t.language)
        updateStatusLine(state: "thinking")
        overlay.show(.thinking(language: language))
        let model = settings.model
        let capture = captureTask, prewarm = prewarmTask
        let client = ollama
        lastAnswerPhase = nil
        firstAudioLogged = false
        let past = history.messages()
        let unclear = PromptBuilder.isUnclear(confidence: t.confidence)
        let brain = chooseBrain()
        switch brain {
        case .online: PipLog.info("brain=online")
        case .local(let reason): PipLog.info("brain=local reason=\(reason)")
        }
        let online = brain == .online
        let streamed = StreamedAnswer(heard: t.text, language: language, languageCode: t.language,
                                      historyTurns: past.count / 2, isOnline: online)
        streamed.target = questionTarget
        currentAnswer = streamed

        answerTask = Task { @MainActor [weak self] in
            // An online answer doesn't wait for the local warm-up; a local one does, as before.
            if !online { await prewarm?.value }
            var shot = await capture?.value
            if shot == nil, !Permissions.screenRecordingGranted(), ScreenRouter.obviouslyAboutScreen(t.text) {
                // Without Screen Recording the model would say "I can't see your screen, describe it".
                // Say how to turn it on instead. Only for questions that name the screen: the model
                // router errs towards "yes", which here would block a plain answer (12/12 replay).
                self?.screenPermissionMissing()
                return
            }
            if shot != nil {
                // Online, Gemini answers the yes/no question: the local model is unloaded then.
                let (needed, how, ms) = online
                    ? await ScreenRouterClient.needsScreen(question: t.text, via: "gemini", doRequests: true,
                                                           ask: Self.askGemini(self?.geminiClient()))
                    : await ScreenRouterClient.needsScreen(client: client, model: model, question: t.text)
                PipLog.info("route screen=\(needed ? "yes" : "no") by=\(how) \(ms)ms")
                if needed {
                    self?.overlay.show(.looking(language: language))
                } else {
                    shot = nil
                }
            }
            if let r = self?.releasedAt {
                PipLog.info("latency release→ready_to_ask=\(Self.ms(ContinuousClock.now - r))ms screen=\(shot != nil ? "yes" : "no")")
            }
            if unclear { PipLog.info("question heard unclearly; the model is told it may be misheard") }
            // Only an online answer that saw the screen may propose a plan; the local model is never told it can act.
            let canAct = online && shot != nil
            streamed.hadScreenshot = shot != nil
            // Only the local model may offer a paste, and only for a do-request (R17).
            let canPaste = ActionIntent.looksLikeDoRequest(t.text)
            streamed.canPaste = canPaste
            let messages = PromptBuilder.messages(history: past, userText: t.text, languageName: language,
                                                  imageBase64: shot?.base64, placement: .afterImage, unclear: unclear,
                                                  canAct: canAct, canPaste: !online && canPaste)
            guard let self, !Task.isCancelled else { return }   // stopped while routing: send nothing
            if online {
                let fallBack = await self.answerOnline(messages, into: streamed)
                guard fallBack else { return }
            }
            // After a fallback the local model gets no PLAN sentence, but may get the paste one (R6, R17).
            let localMessages = online
                ? PromptBuilder.messages(history: past, userText: t.text, languageName: language,
                                         imageBase64: shot?.base64, placement: .afterImage, unclear: unclear,
                                         canPaste: canPaste)
                : messages
            await self.answerLocally(localMessages, model: model, into: streamed)
        }
    }

    /// The client checks the switch again just before sending: read live from the same UserDefaults
    /// (thread-safe) through a fresh PipSettings, which isn't Sendable itself.
    private func geminiClient() -> GeminiClient {
        let keyStore = self.keyStore
        return GeminiClient(model: settings.geminiModel, key: { keyStore.load() },
                            internetAllowed: { PipSettings().allowInternet }, session: geminiSession)
    }

    /// Seconds the screen router waits for Gemini's yes/no before sending the screenshot anyway.
    static let routerTimeout: Double = 4

    /// Asks Gemini a short question and returns its reply text; fails after `routerTimeout`.
    nonisolated static func askGemini(_ gemini: GeminiClient?) -> @Sendable ([ChatMessage]) async throws -> String {
        { messages in
            guard let gemini else { throw CancellationError() }
            return try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    var reply = ""
                    for try await piece in gemini.stream(messages: messages, thinking: GeminiProtocol.defaultThinking) {
                        reply += piece
                    }
                    return reply
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(routerTimeout))
                    throw GeminiError.failure(.timeout)
                }
                defer { group.cancelAll() }
                return try await group.next() ?? ""
            }
        }
    }

    /// The brain for a question asked now.
    private func chooseBrain() -> Brain {
        let allowed = settings.allowInternet
        // The Keychain is read only when the key could be used (internet off wins first anyway).
        return chooser.choose(internetAllowed: allowed, hasKey: allowed && keyStore.hasKey,
                              networkUp: network.isUp, now: Date())
    }

    /// Streams the answer from Gemini; a timer gives up if no text has come within `BrainChooser.firstTextTimeout`.
    /// A failure before any text gets one more try (`FallbackRule.afterFailure`). Returns true when the local
    /// model should answer instead. Returns false when the answer is done, the user stopped it, or Pip gave up.
    private func answerOnline(_ messages: [ChatMessage], into streamed: StreamedAnswer) async -> Bool {
        let gemini = geminiClient()
        var attempt = 1
        while true {
            let stream = Task { @MainActor [weak self] in
                guard !Task.isCancelled else { return }   // stopped before it started: send nothing
                for try await piece in gemini.stream(messages: messages, thinking: GeminiProtocol.defaultThinking) {
                    guard !Task.isCancelled, self?.add(piece, to: streamed) == true else { break }
                }
            }
            // Sets the flag before cancelling, so a timeout is never taken for the user stopping the answer.
            let timer = Task { @MainActor in
                try? await Task.sleep(for: .seconds(BrainChooser.firstTextTimeout))
                guard !Task.isCancelled, !streamed.gotText else { return }
                streamed.timedOut = true
                stream.cancel()
            }
            // The stream runs in its own task (so the timer can stop it alone); the user's stop reaches it here.
            let result = await withTaskCancellationHandler {
                await stream.result
            } onCancel: {
                stream.cancel()
                timer.cancel()
            }
            timer.cancel()
            guard !Task.isCancelled else { return false }   // the user stopped the answer

            let error: Error?
            if streamed.timedOut {
                error = GeminiError.failure(.timeout)
            } else if case .failure(let e) = result {
                error = e
            } else {
                error = nil
            }
            guard let failure = FallbackRule.shouldFallBack(error: error, gotText: streamed.gotText) else {
                if let error {
                    // Some text was already shown and spoken: keep it and end here, so nothing is said twice.
                    PipLog.info("brain=online interrupted reason=\(FallbackRule.failure(for: error)?.logReason ?? "cancelled")")
                } else {
                    chooser.recordSuccess()
                }
                finishAnswer(streamed)
                return false
            }
            let stillOnline = chooseBrain() == .online
            switch FallbackRule.afterFailure(failure, attempt: attempt, stillOnline: stillOnline) {
            case .retry:
                PipLog.info("brain=online retry reason=\(failure.logReason) attempt=\(attempt + 1)")
                streamed.timedOut = false   // no text came, so the next attempt starts clean
                attempt += 1
            case .local(let backoff):
                if backoff { chooser.recordFailure(failure, at: Date()) }
                PipLog.info("brain=online→local reason=\(failure.logReason)")
                syncLocalModel("gemini failed")   // the local model answers this one (and those during a back-off)
                streamed.isOnline = false
                updateStatusLine(state: "thinking")   // "Gemini key not accepted" shows at once
                return true
            case .giveUp:
                // A hiccup, not a reason to load the 2.7 GB local model: say so and let the user ask again.
                PipLog.info("brain=online gave-up reason=\(failure.logReason) attempts=\(attempt)")
                answerTask = nil
                updateStatusLine(state: "idle")
                overlay.show(.message("Gemini didn't answer. Try again in a moment."), hideAfter: 6)
                return false
            }
        }
    }

    /// Streams the answer from the local model, as before the online brain.
    private func answerLocally(_ messages: [ChatMessage], model: String, into streamed: StreamedAnswer) async {
        // Spoken answers are short; the cap also bounds a reply that runs away.
        let request = ChatRequest(model: model, messages: messages,
                                  options: ChatOptions(num_predict: Self.answerTokenCap))
        do {
            for try await chunk in ollama.chat(request) {
                guard !Task.isCancelled else { break }
                guard let piece = chunk.message?.content, !piece.isEmpty else { continue }
                guard add(piece, to: streamed) else { break }
            }
            guard !Task.isCancelled else { return }
            finishAnswer(streamed)
        } catch is CancellationError {
            PipLog.info("answer interrupted by the user")
        } catch {
            guard !Task.isCancelled else { return }
            answerTask = nil
            let message = (error as? OllamaError)?.userMessage ?? "Something went wrong: \(error.localizedDescription)"
            PipLog.error("answer failed: \(message)")
            updateStatusLine(state: "idle")
            overlay.show(.message(message), hideAfter: 8)
        }
    }

    /// Shows and speaks one streamed piece of the answer, from either brain. Returns false once the reply
    /// has started repeating itself; the caller then stops its stream.
    private func add(_ piece: String, to streamed: StreamedAnswer) -> Bool {
        if !streamed.gotText {
            streamed.gotText = true
            if let r = releasedAt { PipLog.info("latency release→first_token=\(Self.ms(ContinuousClock.now - r))ms") }
        }
        streamed.reply += piece
        if RepetitionGuard.isLooping(streamed.reply) {
            PipLog.info("answer stopped: the model was repeating itself")
            streamed.looped = true
            return false
        }
        let phase = BubblePhase.answer(text: Self.visibleText(streamed.reply), language: streamed.language,
                                       heard: streamed.heard, brain: streamed.isOnline ? "online" : "local")
        lastAnswerPhase = phase
        overlay.show(phase)
        for sentence in streamed.splitter.consume(piece) {
            speak(sentence, languageCode: streamed.languageCode)
        }
        return true
    }

    /// Ends an answer that streamed in, from either brain: speaks the last piece, remembers the turn, goes idle.
    private func finishAnswer(_ streamed: StreamedAnswer) {
        if let rest = streamed.splitter.finish(), !streamed.looped {
            speak(rest, languageCode: streamed.languageCode)
        }
        PipLog.info("answer done chars=\(streamed.reply.count) history_turns=\(streamed.historyTurns)")
        history.record(user: streamed.heard, assistant: Self.visibleText(streamed.reply))
        PipLog.debug("reply: \(streamed.reply)")
        answerTask = nil
        updateStatusLine(state: speaker.isSpeaking ? "speaking" : "idle")
        if !speaker.isSpeaking { overlay.show(lastAnswerPhase ?? .message(""), hideAfter: 8) }
        offerPlan(streamed)
        offerPaste(streamed)
    }

    // MARK: Control

    /// An online answer that saw the screen and ended with a valid PLAN line: Pip speaks the steps and
    /// shows the plan panel. Nothing happens on screen before Do it.
    private func offerPlan(_ streamed: StreamedAnswer) {
        guard streamed.isOnline, streamed.hadScreenshot, !streamed.looped,
              let plan = ControlProtocol.plan(fromReply: streamed.reply),
              let target = streamed.target, !target.isTerminated else { return }
        PipLog.info("plan offered steps=\(plan.steps.count)")
        let lines = ControlTurn.planLines(plan.steps)
        for line in lines { speak(line, languageCode: streamed.languageCode) }
        showPlanPanel(plan, lines: lines, streamed: streamed, target: target)
    }

    private func showPlanPanel(_ plan: ControlPlan, lines: [String], streamed: StreamedAnswer, target: NSRunningApplication) {
        controlPanel.show(title: ControlText.clip(plan.goal), lines: lines,
                          note: "Pip will look at your screen and type/click for you. Esc stops it.",
                          numbered: false) { [weak self] approved in
            self?.planAnswered(approved, plan: plan, lines: lines, streamed: streamed, target: target)
        }
    }

    /// A local answer to a do-request that ends with a PASTE line: the panel shows the first rows and, after
    /// one Do it, Pip pastes the text into the app the user was in. The PASTE line itself is never shown or spoken.
    private func offerPaste(_ streamed: StreamedAnswer) {
        guard !streamed.isOnline, streamed.canPaste, !streamed.looped,
              let text = ControlProtocol.paste(fromReply: streamed.reply),
              let target = streamed.target, !target.isTerminated else { return }
        let rowCount = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        PipLog.info("paste offered rows=\(rowCount) len=\(text.count)")
        showPastePanel(text, streamed: streamed, target: target)
    }

    private func showPastePanel(_ text: String, streamed: StreamedAnswer, target: NSRunningApplication) {
        let name = target.localizedName ?? "the app"
        controlPanel.show(title: ControlText.clip("Paste this into \(name)?"), lines: ControlText.pasteRows(text),
                          note: "Pip will paste into the selected cell or field.",
                          numbered: false) { [weak self] approved in
            self?.pasteAnswered(approved, text: text, streamed: streamed, target: target)
        }
    }

    private func pasteAnswered(_ approved: Bool, text: String, streamed: StreamedAnswer, target: NSRunningApplication) {
        guard approved else {
            PipLog.info("paste declined")
            return
        }
        guard Permissions.accessibilityGranted() else {
            PipLog.info("paste: asking for Accessibility")
            Permissions.requestAccessibility()
            if let url = Permissions.accessibilitySettingsURL { NSWorkspace.shared.open(url) }
            let message = "Allow Pip in System Settings → Privacy & Security → Accessibility, then click Do it."
            overlay.show(.message(message), hideAfter: 10)
            speak(message, languageCode: "en")
            showPastePanel(text, streamed: streamed, target: target)
            return
        }
        guard !target.isTerminated else { return }
        let rows = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        Task { @MainActor [weak self] in
            guard let self else { return }
            target.activate()
            try? await Task.sleep(for: .milliseconds(300))
            // R18: never paste into a password field; hand back to the user.
            let focus = self.macController.focusSecurity()
            if let message = ControlRules.secureMessage(focus) {
                PipLog.info("paste: not pasting focus=\(focus)")
                self.overlay.show(.message(message), hideAfter: 8)
                self.speak(message, languageCode: "en")
                return
            }
            PipLog.info("paste rows=\(rows) len=\(text.count)")
            await self.macController.paste(text)
            self.overlay.show(.message("Pasted."), hideAfter: 4)
        }
    }

    private func planAnswered(_ approved: Bool, plan: ControlPlan, lines: [String], streamed: StreamedAnswer,
                              target: NSRunningApplication) {
        guard approved else {
            PipLog.info("plan declined")
            return
        }
        // Accessibility is asked for on the first Do it, never at launch.
        guard Permissions.accessibilityGranted() else {
            PipLog.info("plan: asking for Accessibility")
            Permissions.requestAccessibility()
            if let url = Permissions.accessibilitySettingsURL { NSWorkspace.shared.open(url) }
            let message = "Allow Pip in System Settings → Privacy & Security → Accessibility, then click Do it."
            overlay.show(.message(message), hideAfter: 10)
            speak(message, languageCode: "en")
            showPlanPanel(plan, lines: lines, streamed: streamed, target: target)
            return
        }
        guard chooseBrain() == .online else {
            PipLog.info("plan: not online, not starting")
            let message = "Pip needs the internet to do this."
            overlay.show(.message(message), hideAfter: 8)
            speak(message, languageCode: "en")
            return
        }
        guard !target.isTerminated else { return }
        speaker.stop()   // the plan was read out; the run speaks only questions and the end
        let languageCode = streamed.languageCode
        let heard = streamed.heard
        let settings = self.settings
        let session = ControlSession(
            plan: plan, languageName: streamed.language, target: target, gemini: geminiClient(),
            controller: macController, watcher: stopWatcher, overlay: overlay, panel: controlPanel,
            bundleID: Bundle.main.bundleIdentifier ?? "local.pip.Pip",
            debugDir: { settings.debugMode ? AppPaths.debugDir() : nil },
            speak: { [weak self] text in self?.speak(text, languageCode: languageCode) },
            onEnd: { [weak self] message in self?.controlEnded(message, heard: heard, languageCode: languageCode) })
        controlSession = session
        updateStatusLine(state: "doing the plan")
        session.start()
    }

    /// Shows and speaks how the run ended, and remembers it in the chat history.
    private func controlEnded(_ message: String, heard: String, languageCode: String) {
        controlSession = nil
        controlEndedAt = .now
        lastAnswerPhase = .message(message)
        overlay.show(.message(message), hideAfter: 8)
        speak(message, languageCode: languageCode)
        history.record(user: heard, assistant: "I did this on your screen: \(message)")
        updateStatusLine(state: "idle")
    }

    /// A screen question while Screen Recording is off: says how to turn it on and opens that
    /// settings page (once per launch, so it doesn't keep popping up).
    private func screenPermissionMissing() {
        answerTask = nil
        updateStatusLine(state: "idle")
        overlay.show(.message("I can't see your screen yet. Turn on Pip in System Settings → Privacy & Security → "
                              + "Screen & System Audio Recording, then ask again."), hideAfter: 10)
        PipLog.info("screen question without Screen Recording permission")
        if !openedScreenSettings, let url = Permissions.screenRecordingSettingsURL {
            openedScreenSettings = true
            NSWorkspace.shared.open(url)
        }
    }

    /// Most tokens one answer may use (about 200 words).
    static let answerTokenCap = 300

    /// Stops any answer in progress (pressing the hotkey again interrupts Pip).
    private func interruptAnswer() {
        if answerTask != nil || speaker.isSpeaking { PipLog.info("interrupting the current answer") }
        answerTask?.cancel()
        answerTask = nil
        currentAnswer = nil
        speaker.stop()
    }

    /// The reply as shown in the bubble: without the POINT line (that's for the pointer).
    /// Speaks one piece of an answer without its markdown marks (the voice would read "**" out).
    private func speak(_ piece: String, languageCode: String) {
        let clean = AnswerText.spoken(piece)
        if !clean.isEmpty { speaker.enqueue(clean, languageCode: languageCode) }
    }

    static func visibleText(_ reply: String) -> String { AnswerText.visible(reply) }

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

    nonisolated private static func ms(_ d: Duration) -> Int {
        Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    nonisolated private static func timestamp() -> String {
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
        let newChat = NSMenuItem(title: "New Chat", action: #selector(startNewChat), keyEquivalent: "")
        newChat.target = self
        menu.addItem(newChat)
        debugItem.target = self
        debugItem.state = settings.debugMode ? .on : .off
        menu.addItem(debugItem)
        menu.addItem(.separator())
        internetItem.target = self
        internetItem.state = settings.allowInternet ? .on : .off
        menu.addItem(internetItem)
        keyItem.target = self
        menu.addItem(keyItem)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Pip", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        menu.delegate = self
        statusItem.menu = menu
    }

    /// The network and back-offs change on their own, so the brain shown is refreshed when the menu opens.
    func menuWillOpen(_ menu: NSMenu) {
        updateStatusLine(state: lastState)
    }

    private func setIcon(active: Bool) {
        let name = active ? "waveform.circle.fill" : "waveform"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Pip")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    private func updateStatusLine(state: String) {
        let key = activeHotkey?.displayName ?? "no hotkey (registration failed)"
        lastState = state
        statusLine.title = "Pip — \(state) · hold \(key) · \(brainStatus)"
    }

    /// The brain the next question would use, or that Google refused the key.
    private var brainStatus: String {
        if chooser.lastFailure == .keyRejected { return "Gemini key not accepted" }
        return chooseBrain() == .online ? "online (Gemini)" : "local"
    }

    @objc private func startNewChat() {
        interruptAnswer()
        history.clear()
        PipLog.info("new chat")
        overlay.show(.message("New chat — earlier questions forgotten."), hideAfter: 2)
    }

    @objc private func toggleDebug() {
        settings.debugMode.toggle()
        debugItem.state = settings.debugMode ? .on : .off
        PipLog.info("debug mode \(settings.debugMode ? "on" : "off")")
    }

    @objc private func toggleInternet() {
        if settings.allowInternet {
            turnInternetOff()
        } else if keyStore.hasKey {
            settings.allowInternet = true
            PipLog.info("allow internet on")
            refreshInternetUI()
            syncLocalModel("internet on")
        } else {
            // No key yet: ask for one; the switch turns on only after a successful Save.
            openKeyWindow(turnOnAfterSave: true)
        }
    }

    /// Allow Internet goes off (the switch, or the key was removed). An online answer stops at once, as
    /// the hotkey would stop it: while Gemini still sends it and while it is still spoken. A local answer
    /// (also one that fell back) goes on.
    private func turnInternetOff() {
        settings.allowInternet = false
        PipLog.info("allow internet off")
        controlSession?.stop("internet off")
        if currentAnswer?.isOnline == true, answerTask != nil || speaker.isSpeaking {
            interruptAnswer()
            updateStatusLine(state: "idle")
            overlay.show(lastAnswerPhase ?? .message("Internet off — answer stopped."), hideAfter: 4)
        }
        refreshInternetUI()
        syncLocalModel("internet off")
    }

    @objc private func showKeyWindow() { openKeyWindow(turnOnAfterSave: false) }

    private func openKeyWindow(turnOnAfterSave: Bool) {
        GeminiKeyWindowController.show(
            store: keyStore,
            onSaved: { [weak self] in
                guard let self else { return }
                self.chooser = BrainChooser()   // a new key is tried at once, even during a back-off
                if turnOnAfterSave {
                    self.settings.allowInternet = true
                    PipLog.info("allow internet on")
                }
                self.refreshInternetUI()
                self.syncLocalModel("key saved")
            },
            onRemoved: { [weak self] in
                guard let self else { return }
                self.chooser = BrainChooser()   // "key not accepted" was about the key just removed
                if self.settings.allowInternet {
                    self.turnInternetOff()
                } else {
                    self.refreshInternetUI()
                }
            })
    }

    private func refreshInternetUI() {
        internetItem.state = settings.allowInternet ? .on : .off
        updateStatusLine(state: lastState)
    }
}

/// One answer as it streams in, from either brain: what to show and speak, and how far it got.
@MainActor
private final class StreamedAnswer {
    let heard: String
    let language: String
    let languageCode: String
    let historyTurns: Int
    /// Gemini is answering. False for the local model, also after a fallback.
    var isOnline: Bool
    var reply = ""
    var splitter = SentenceSplitter()
    var gotText = false
    var looped = false
    /// Set by the first-text timer just before it stops the Gemini request.
    var timedOut = false
    /// A screenshot went with the question (a plan is offered only then).
    var hadScreenshot = false
    /// The app in front when the question was asked: where a plan acts.
    var target: NSRunningApplication?
    /// The question was a do-request answered by the local model, which may end with a PASTE line.
    var canPaste = false

    init(heard: String, language: String, languageCode: String, historyTurns: Int, isOnline: Bool) {
        self.heard = heard
        self.language = language
        self.languageCode = languageCode
        self.historyTurns = historyTurns
        self.isOnline = isOnline
    }
}
