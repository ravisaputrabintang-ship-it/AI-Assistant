import AppKit
import Carbon.HIToolbox
import PipCore
import PipEngine
import PipUI

/// Central `@MainActor` turn coordinator owning Pip's runtime state machine:
/// - Monotonic `turnID` prevents stale STT / network / TTS callbacks from racing new turns.
/// - Runs hands-free `WakeWordDetector` ("Pip" / "Hello Pip") in parallel with global push-to-talk `HotkeyManager`.
/// - Executes direct intents via single-pass Gemini Function Calling + Google Search Grounding + Weather/Location +
///   universal `MacAutomationDriver` + `TextInjector`, with hard-gated Tier 3 safety confirmations.
/// - Routes speech output through `TTSRouter` (Gemini 3.8 Flash-Lite Neural TTS online, hardened `SystemTTSEngine` offline).
@MainActor
final class PipCoordinator {
    let settings = PipSettings()
    let keyStore = GeminiKeyStore()
    let overlay = OverlayController()
    let pointerHighlight = PointerHighlightController()
    let controlPanel = ApprovalPanelController()
    let macController = MacController()
    let stopWatcher = StopWatcher()
    let recorder = AudioRecorder()
    let network = NetworkWatcher()
    let locationProvider = CoreLocationProvider()
    let companionServer = PipCompanionServer()
    let loginItemManager: any LoginItemManaging = MacLoginItemManager()

    private let geminiSession = URLSession(configuration: .ephemeral)
    private let weatherService: WeatherService
    private let locationService: LocationService
    private let driver: MacAutomationDriver
    private let systemTTS: SystemTTSEngine
    private let pcmPlayer = AVAudioPCMStreamPlayer()
    private var ttsRouter: TTSRouter!
    private var hotkey: HotkeyManager!
    private var wakeDetector: WakeWordDetector?
    private var recognizer: SpeechRecognizer?
    private var sileroVAD: SileroVAD?

    private var activeHotkey: HotkeyChoice?
    private var chooser = BrainChooser()
    private var echoGuard = EchoGuard()
    private var history = ChatHistory()
    private var controlSession: ControlSession?
    private var controlEndedAt: ContinuousClock.Instant?
    private var questionTarget: NSRunningApplication?
    private var lastExternalApp: NSRunningApplication?
    private var appActivationObserver: NSObjectProtocol?

    // Turn lifecycle & cancellation (eliminates stale callback races)
    private var turnID: UInt64 = 0
    private var isRecording = false
    private var isTranscribing = false
    private var pressedAt: ContinuousClock.Instant?
    private var releasedAt: ContinuousClock.Instant?
    private var firstAudioLogged = false
    private var lastAnswerPhase: BubblePhase?
    private var sttTask: Task<Void, Never>?
    private var answerTask: Task<Void, Never>?
    private var captureTask: Task<Screenshot?, Never>?
    private var currentAnswerOnline = false
    private var askedForScreen = false
    private var openedScreenSettings = false
    private var openedAccessibilitySettings = false
    private var activeToolTakeoverReason: String?
    private var planApproval = PlanApproval()

    var onStatusChanged: ((_ state: String, _ hotkeyLabel: String, _ brainLabel: String) -> Void)?
    var onIconActiveChanged: ((Bool) -> Void)?
    var onOpenControlCenter: ((ControlCenterSection?) -> Void)?

    private var lastState = "starting"

    init() {
        let s = self.settings
        self.weatherService = WeatherService(
            internetAllowed: { s.allowInternet },
            weatherEnabled: { s.weatherEnabled }
        )
        self.locationService = LocationService(
            osProvider: locationProvider,
            weatherService: weatherService,
            internetAllowed: { s.allowInternet },
            ipFallbackEnabled: { s.ipGeolocationFallback },
            manualCity: { s.manualLocationCity }
        )
        let pointer = self.pointerHighlight
        self.driver = MacAutomationDriver(
            controller: macController,
            bundleID: Bundle.main.bundleIdentifier ?? "local.pip.Pip",
            debugDirProvider: { s.debugMode ? AppPaths.debugDir() : nil },
            onPointerHighlight: { pt, label in
                Task { @MainActor in pointer.show(atTopLeftPoint: pt, label: label) }
            }
        )
        self.systemTTS = SystemTTSEngine(configProvider: { s.ttsConfig })

        let neuralTTS = GeminiNeuralTTSEngine(
            clientProvider: { [weak self] in
                guard let self, self.chooseBrain() == .online else { return nil }
                return self.geminiClient()
            },
            configProvider: { s.ttsConfig },
            pcmPlayer: pcmPlayer,
            fallback: systemTTS
        )
        self.ttsRouter = TTSRouter(
            neural: neuralTTS,
            system: systemTTS,
            providerChoice: { s.ttsProvider },
            isOnline: { [weak self] in self?.chooseBrain() == .online }
        )
    }

    // MARK: Lifecycle

    func start() {
        let s = settings
        PipLog.debugEnabled = { s.debugMode }
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            lastExternalApp = front
        }
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != getpid() else { return }
            Task { @MainActor [weak self] in
                self?.lastExternalApp = app
            }
        }
        SystemTTSEngine.warmVoiceCache()
        recorder.setInputDevice(uid: s.inputDeviceUID)

        overlay.levelProvider = { [weak self] in self?.recorder.level ?? 0 }
        overlay.settingsProvider = { [weak self] in self?.settings ?? PipSettings() }
        overlay.onInsertRequested = { [weak self] text in self?.insertTextIntoActiveApp(text) }
        overlay.onStopRequested = { [weak self] in self?.stopActiveWork() }
        overlay.onOpenControlCenter = { [weak self] in self?.onOpenControlCenter?(nil) }

        ttsRouter.onFirstAudio = { [weak self] in
            guard let self else { return }
            Task { await self.wakeDetector?.setTTSActive(true) }
            if let t = self.releasedAt, !self.firstAudioLogged {
                self.firstAudioLogged = true
                PipLog.info("latency release→first_audio=\(Self.ms(ContinuousClock.now - t))ms")
            }
        }
        ttsRouter.onFinished = { [weak self] in
            guard let self else { return }
            Task { await self.wakeDetector?.setTTSActive(false) }
            guard self.answerTask == nil, !self.isRecording, self.controlSession?.isRunning != true else { return }
            let hideDelay = self.settings.panelAutoHideSeconds
            self.overlay.show(self.lastAnswerPhase ?? .message(""), hideAfter: hideDelay > 0 ? hideDelay : nil)
            self.emitStatus("idle")
        }

        network.start { [weak self] up in
            Task { @MainActor [weak self] in
                if !up { self?.controlSession?.stop("offline") }
                if let self { self.emitStatus(self.lastState) }
            }
        }

        hotkey = HotkeyManager(
            onPress: { [weak self] in self?.hotkeyDown() },
            onRelease: { [weak self] in self?.hotkeyUp() }
        )
        registerHotkey()

        if Permissions.microphone() == .granted {
            AudioRecorder.warmUp()
        }
        loadSpeechModels()

        // Pre-resolve location in the background so ContextEnvelope has live city/timezone ready
        Task { _ = await locationService.resolve() }

        if settings.companionServerEnabled {
            configureCompanionServer(enabled: true, port: settings.companionPort)
        }
    }

    func shutdown() {
        if let appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivationObserver)
            self.appActivationObserver = nil
        }
        hotkey?.unregister()
        controlSession?.stop("cancelled")
        Task {
            await wakeDetector?.stop()
            await companionServer.stop()
        }
        recorder.stopContinuous()
        ttsRouter.stop()
        PipLog.info("Pip quitting")
        PipLog.flush()
    }

    // MARK: Settings & Control Center Integration

    private var appliedLoginItem: Bool?

    func applySettingsChanged() {
        overlay.applyAppearance()
        recorder.setInputDevice(uid: settings.inputDeviceUID)
        ttsRouter.applyConfig(settings.ttsConfig)
        // Asking macOS about the login item is slow; a slider drag must not repeat it.
        if appliedLoginItem != settings.autoStartOnLogin {
            appliedLoginItem = settings.autoStartOnLogin
            _ = loginItemManager.setEnabled(settings.autoStartOnLogin)
        }
        emitStatus(lastState)
    }

    func registerHotkey() {
        let preferred = settings.hotkey
        let status = hotkey.register(preferred, customKeyCode: settings.customHotkeyKeyCode,
                                     customModifiers: settings.customHotkeyModifiers)
        PipLog.info("hotkey registered \(preferred.rawValue) status=\(status)")
        if status == noErr {
            activeHotkey = preferred
        } else {
            let fallback: HotkeyChoice = preferred == .optionSpace ? .controlOptionSpace : .optionSpace
            let fbStatus = hotkey.register(fallback)
            PipLog.info("hotkey fallback \(fallback.rawValue) status=\(fbStatus)")
            activeHotkey = fbStatus == noErr ? fallback : nil
        }
        emitStatus("idle")
    }

    func setWakeWordEnabled(_ enabled: Bool) {
        if enabled {
            startWakeWordIfReady()
        } else {
            Task {
                await wakeDetector?.stop()
                recorder.stopContinuous()
            }
            PipLog.info("wake word disabled")
        }
        emitStatus(lastState)
    }

    func setInputDevice(_ uid: String?) {
        recorder.setInputDevice(uid: uid)
    }

    func previewVoice(_ text: String) {
        PipLog.info("voice preview online=\(chooseBrain() == .online) provider=\(settings.ttsProvider.rawValue)")
        ttsRouter.stop()
        echoGuard.recordSpoken(text, at: Date())
        ttsRouter.enqueue(text, languageCode: "en")
    }

    func startNewChat() {
        interruptTurn()
        history.clear()
        PipLog.info("new chat")
        overlay.show(.message("New chat — earlier questions forgotten."), hideAfter: 2.5)
    }

    func toggleAllowInternet(openKeyWindow: () -> Void) {
        if settings.allowInternet {
            turnInternetOff()
        } else if keyStore.hasKey {
            settings.allowInternet = true
            PipLog.info("allow internet on")
            emitStatus(lastState)
        } else {
            openKeyWindow()
        }
    }

    func turnInternetOff() {
        settings.allowInternet = false
        PipLog.info("allow internet off")
        controlSession?.stop("internet off")
        if currentAnswerOnline, answerTask != nil || ttsRouter.isSpeaking {
            interruptTurn()
            emitStatus("idle")
            overlay.show(lastAnswerPhase ?? .message("Internet off — answer stopped."), hideAfter: 4)
        }
        emitStatus(lastState)
    }

    func onAPIKeySaved(turnOnInternet: Bool) {
        chooser = BrainChooser()
        if turnOnInternet { settings.allowInternet = true }
        emitStatus(lastState)
    }

    func onAPIKeyRemoved() {
        chooser = BrainChooser()
        if settings.allowInternet { turnInternetOff() } else { emitStatus(lastState) }
    }

    func configureCompanionServer(enabled: Bool, port: Int) {
        let server = companionServer
        Task { [weak self] in
            if enabled {
                do {
                    try await server.start(
                        port: port,
                        onCommand: { [weak self] text in
                            Task { @MainActor [weak self] in self?.submitTypedPrompt(text) }
                        },
                        onStop: { [weak self] in
                            Task { @MainActor [weak self] in self?.stopActiveWork() }
                        },
                        onApproval: { _, _ in }
                    )
                } catch {
                    PipLog.error("companion server start failed: \(error)")
                }
            } else {
                await server.stop()
            }
        }
    }

    func liveStatusSummary() async -> (brain: String, location: String, companionURI: String) {
        let loc = await locationService.cachedLocation()?.displayName ?? (settings.manualLocationCity.isEmpty ? "Resolving…" : settings.manualLocationCity)
        let uri = await companionServer.isRunning ? await companionServer.pairingQRPayload() : ""
        return (brainStatus, loc, uri)
    }

    /// Submits a direct text prompt (from Control Center Quick Command or Mobile Companion).
    func submitTypedPrompt(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        interruptTurn()
        turnID &+= 1
        let activeTurn = turnID
        let front = NSWorkspace.shared.frontmostApplication
        questionTarget = (front?.processIdentifier == getpid() ? nil : front) ?? lastExternalApp
        releasedAt = .now
        let lang = TextLanguage.hypotheses(clean, preferred: settings.preferredLanguages)
            .max(by: { $0.value < $1.value })?.key ?? "en"
        let t = Transcript(text: clean, language: lang, overridden: false, noSpeechProb: 0, topLanguages: [(lang, 1.0)], ms: 0)
        startSpeculativeCapture()
        answer(t, turnID: activeTurn)
    }

    func insertTextIntoActiveApp(_ text: String) {
        let target = questionTarget ?? lastExternalApp
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.driver.textInjector.inject(text, into: target)
            switch result {
            case .blocked(let reason), .failed(let reason):
                self.overlay.show(.message(reason), hideAfter: 5)
            case .copiedToClipboardFallback(let reason):
                self.handleMissingPermission(.accessibility, summary: reason, usedFallback: true)
            case .insertedViaAX, .insertedViaClipboardPaste, .insertedViaTyping:
                break
            }
        }
    }

    func stopActiveWork() {
        controlSession?.stop("esc")
        stopWatcher.stop()
        interruptTurn()
        emitStatus("idle")
        overlay.show(.message("Stopped."), hideAfter: 2.5)
    }

    // MARK: Speech Models & Wake Word

    private func loadSpeechModels() {
        Task.detached(priority: .userInitiated) { [weak self] in
            WhisperEngine.silenceLogs()
            let started = ContinuousClock.now
            let vad = SileroVAD()
            do {
                let rec = try SpeechRecognizer()
                let elapsed = Self.ms(ContinuousClock.now - started)
                PipLog.info("whisper ready in \(elapsed)ms vad=\(vad != nil)")
                await MainActor.run {
                    guard let self else { return }
                    self.recognizer = rec
                    self.sileroVAD = vad
                    if self.settings.wakeWordEnabled {
                        self.startWakeWordIfReady()
                    }
                }
            } catch {
                PipLog.error("whisper failed to load: \(error)")
                await MainActor.run { self?.emitStatus("speech model missing — run setup.sh") }
            }
        }
    }

    private func startWakeWordIfReady() {
        guard settings.wakeWordEnabled, Permissions.microphone() == .granted, let rec = recognizer else { return }
        let s = settings
        let scorer = DebugAudioWakeScorer(base: WhisperWakeWordScorer(engine: rec.engine), enabled: { s.debugMode })
        let player = pcmPlayer
        let detector = WakeWordDetector(
            ringBuffer: recorder.ringBuffer,
            vad: sileroVAD,
            scorer: scorer,
            phrases: { s.wakeWordPhrases },
            sensitivity: { s.wakeWordSensitivity },
            bargeIn: { s.bargeInEnabled },
            duckingEnabled: { s.ttsDuckingEnabled },
            ttsOutputRMS: { player.currentOutputRMS }
        )
        self.wakeDetector = detector
        let audioRec = recorder
        Task { [weak self] in
            do {
                try await audioRec.startContinuous()
                await detector.start { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.handleWakeWordEvent(event)
                    }
                }
                PipLog.info("hands-free wake word active phrases=\(s.wakeWordPhrases.joined(separator: ","))")
            } catch {
                PipLog.error("wake word audio pipeline failed: \(error)")
            }
        }
    }

    private func handleWakeWordEvent(_ event: WakeWordEvent) {
        switch event {
        case .duckingChanged(let gain):
            ttsRouter.setDuckingGain(gain, rampMs: gain < 1.0 ? 25 : 120)
        case .bargeInTriggered:
            PipLog.info("voice barge-in triggered; interrupting TTS and listening")
            interruptTurn()
            ttsRouter.setDuckingGain(1.0, rampMs: 10)
            let front = NSWorkspace.shared.frontmostApplication
            questionTarget = (front?.processIdentifier == getpid() ? nil : front) ?? lastExternalApp
            if settings.wakeChimeEnabled {
                pcmPlayer.playWakeChime(volume: settings.ttsVolume)
            }
            onIconActiveChanged?(true)
            emitStatus("listening")
            overlay.show(.listening(wakePhrase: "barge-in"))
            startSpeculativeCapture()
        case .triggered(let phrase):
            interruptTurn()
            let front = NSWorkspace.shared.frontmostApplication
            questionTarget = (front?.processIdentifier == getpid() ? nil : front) ?? lastExternalApp
            if settings.wakeChimeEnabled {
                pcmPlayer.playWakeChime(volume: settings.ttsVolume)
            }
            onIconActiveChanged?(true)
            emitStatus("listening")
            overlay.show(.listening(wakePhrase: phrase))
            startSpeculativeCapture()
        case .commandCaptured(let clip):
            onIconActiveChanged?(false)
            releasedAt = .now
            turnID &+= 1
            transcribe(AudioMath.trimSilence(clip), turnID: turnID, stripWakePrefix: true)
        case .timedOut:
            onIconActiveChanged?(false)
            emitStatus("idle")
            overlay.hide()
        }
    }

    // MARK: Push-to-Talk Hotkey

    private func hotkeyDown() {
        if let session = controlSession, session.isRunning {
            PipLog.info("hotkey down: stopping control run")
            session.stop("hotkey")
            return
        }
        if let ended = controlEndedAt, ContinuousClock.now - ended < .milliseconds(500) {
            return
        }
        if controlPanel.isShowing {
            controlPanel.close()
        }
        let front = NSWorkspace.shared.frontmostApplication
        questionTarget = (front?.processIdentifier == getpid() ? nil : front) ?? lastExternalApp
        pressedAt = .now
        onIconActiveChanged?(true)
        PipLog.info("hotkey down")
        interruptTurn()
        turnID &+= 1
        let activeTurn = turnID

        switch Permissions.microphone() {
        case .granted:
            Task { await wakeDetector?.setPaused(true) }
            startRecordingAsync(turnID: activeTurn)
            startSpeculativeCapture()
        case .notAsked:
            emitStatus("asking for microphone access")
            overlay.show(.message("Allow microphone access, then hold the keys again."), hideAfter: 5)
            Permissions.requestMicrophone { granted in
                if granted { AudioRecorder.warmUp() }
            }
        case .denied:
            emitStatus("microphone access is off")
            overlay.show(.message("Microphone access is off. Open Control Center → Permissions to enable it."), hideAfter: 6)
            if let url = Permissions.microphoneSettingsURL { NSWorkspace.shared.open(url) }
        }
    }

    private func hotkeyUp() {
        let held = pressedAt.map { ContinuousClock.now - $0 } ?? .zero
        pressedAt = nil
        releasedAt = .now
        onIconActiveChanged?(false)
        PipLog.info("hotkey up held=\(Self.ms(held))ms")
        guard isRecording else { return }
        isRecording = false
        emitStatus("idle")

        let clip = recorder.stop()
        if settings.wakeWordEnabled {
            Task { await wakeDetector?.setPaused(false) }
        }
        let trimmed = AudioMath.trimSilence(clip)
        let verdict = AudioGate.verdict(raw: clip, trimmed: trimmed)
        PipLog.info(String(format: "clip %.2fs rms=%.4f trimmed=%.2fs verdict=%@",
                           clip.duration, AudioMath.rms(clip.samples[...]), trimmed.duration, verdict.rawValue))
        if settings.debugMode {
            let url = AppPaths.debugDir().appendingPathComponent("clip-\(Self.timestamp()).wav")
            try? AudioFileIO.writeWAV(clip, to: url)
        }
        switch verdict {
        case .accept:
            transcribe(trimmed, turnID: turnID, stripWakePrefix: false)
        case .tooShort:
            overlay.show(.message("Too short. Hold the keys while you talk."), hideAfter: 2.5)
        case .tooQuiet:
            overlay.show(.message("I didn't hear anything. Check your microphone in Control Center."), hideAfter: 3)
        }
    }

    private func startRecordingAsync(turnID id: UInt64) {
        isRecording = true
        emitStatus("listening")
        overlay.show(.listening())
        Task { @MainActor [weak self] in
            guard let self, self.turnID == id, self.isRecording else { return }
            do {
                try await self.recorder.startAsync()
            } catch {
                guard self.turnID == id else { return }
                self.isRecording = false
                self.emitStatus("microphone error")
                self.overlay.show(.message("Couldn't start the microphone. Check Control Center → Voice & Audio."), hideAfter: 4)
                PipLog.error("recording failed to start: \(error)")
            }
        }
    }

    // MARK: Speech-to-Text (Non-Blocking + Turn-ID Race-Free)

    private func transcribe(_ clip: AudioClip, turnID id: UInt64, stripWakePrefix: Bool) {
        guard let recognizer else {
            emitStatus("still loading speech model")
            overlay.show(.message("Still loading the speech model. Try again in a moment."), hideAfter: 3)
            return
        }
        emitStatus("transcribing")
        overlay.show(.transcribing)
        isTranscribing = true
        let preferred = settings.preferredLanguages
        let wakePhrases = settings.wakeWordPhrases
        let home = LanguageCheck.homeLanguage(systemLanguages: Locale.preferredLanguages, preferred: preferred)
        let rms = AudioMath.rms(clip.samples[...])
        let handsFree = stripWakePrefix

        sttTask?.cancel()
        sttTask = Task { @MainActor [weak self] in
            var phase = BubblePhase.message("Sorry, I didn't catch that.")
            var heard: Transcript?
            var wasEcho = false
            do {
                if var t = try await recognizer.recognizeAsync(clip, preferred: preferred, home: home) {
                    if stripWakePrefix, let matched = WakePhraseMatcher.match(t.text, phrases: wakePhrases),
                       !matched.trailingCommand.isEmpty {
                        t.text = matched.trailingCommand
                    }
                    if MadeUpPhraseFilter.isNonSpeech(t.text) || MadeUpPhraseFilter.isLikelyMadeUp(t.text, rms: rms) {
                        PipLog.info("stt dropped non-speech/hallucination chars=\(t.text.count) ms=\(t.ms)")
                    } else if handsFree, let self, self.echoGuard.isEcho(t.text, now: Date()) {
                        // A hands-free capture that is only Pip's own voice coming back through the microphone.
                        PipLog.info("stt dropped echo of Pip's own voice chars=\(t.text.count) ms=\(t.ms)")
                        wasEcho = true
                    } else {
                        PipLog.info("stt lang=\(t.language) chars=\(t.text.count) ms=\(t.ms)")
                        PipLog.debug("transcript: \(t.text)")
                        phase = .heard(text: t.text, language: LanguageInfo.englishName(for: t.language))
                        heard = t
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                PipLog.error("stt failed: \(error)")
                phase = .message("Speech recognition failed. See ~/Library/Logs/Pip/pip.log.")
            }

            guard let self, self.turnID == id, !self.isRecording else { return }
            self.isTranscribing = false
            self.sttTask = nil
            if let heard {
                self.answer(heard, turnID: id)
            } else if wasEcho {
                self.emitStatus("idle")
                self.overlay.hide()
            } else {
                self.emitStatus("idle")
                self.overlay.show(phase, hideAfter: 3)
            }
        }
    }

    // MARK: Single-Pass Direct Intent Engine (Function Calling + Grounding + Local Fallback)

    private func answer(_ t: Transcript, turnID id: UInt64) {
        let language = LanguageInfo.englishName(for: t.language)
        emitStatus("thinking")
        overlay.show(.thinking(language: language))
        let capture = captureTask
        lastAnswerPhase = nil
        firstAudioLogged = false
        let past = history.messages()
        let unclear = PromptBuilder.isUnclear(confidence: t.confidence)
        let brain = chooseBrain()
        currentAnswerOnline = brain == .online
        PipLog.info("turn=\(id) brain=\(brain == .online ? "online" : "unavailable") lang=\(t.language)")

        answerTask?.cancel()
        answerTask = Task { @MainActor [weak self] in
            guard let self, self.turnID == id else { return }
            let turnStarted = ContinuousClock.now

            // 1. Capture rich active window context (app, web-app category, window title, focused field) off @MainActor
            let windowCtx = await self.driver.currentWindowContext(fallbackApp: self.questionTarget)
            let plan = IntentContextRouter.route(utterance: t.text, windowContext: windowCtx)
            PipLog.info("route plan=\(plan.reason) shot=\(plan.attachScreenshot) ui=\(plan.preloadUISnapshot) search=\(plan.enableSearchGrounding) fast=\(plan.localFastPath?.name ?? "none")")

            // 2. Atomic OS local fast-path (<50 ms, zero LLM round-trip, works offline too)
            if let fastCall = plan.localFastPath {
                let (res, _) = await self.executeToolWithPolicy(fastCall, windowContext: windowCtx)
                if self.turnID == id { self.stopWatcher.stop() }
                guard self.turnID == id, !Task.isCancelled else { return }
                if let perm = res.missingPermission {
                    self.handleMissingPermission(perm, summary: res.summary, usedFallback: res.usedFallback)
                }
                let phase = BubblePhase.message(res.summary)
                self.lastAnswerPhase = phase
                self.overlay.show(phase, hideAfter: self.settings.panelAutoHideSeconds > 0 ? self.settings.panelAutoHideSeconds : nil)
                self.speak(res.summary, languageCode: t.language)
                PipLog.recordLatency(LatencyRecord(
                    timestamp: ISO8601DateFormatter().string(from: Date()),
                    turnID: id, brain: "fast-path", language: t.language,
                    sttMs: t.ms, firstTokenMs: self.releasedAt.map { Self.ms(ContinuousClock.now - $0) },
                    totalMs: Self.ms(ContinuousClock.now - turnStarted),
                    usedScreen: false, toolCount: 1
                ))
                self.answerTask = nil
                self.emitStatus(self.ttsRouter.isSpeaking ? "speaking" : "idle")
                return
            }

            // Everything below needs Gemini. Without it, say why instead of staying silent.
            if case .unavailable(let reason) = brain {
                self.reportUnavailable(OfflineNotice.message(reason: reason), reason: reason)
                return
            }

            // 3. Preload Turn-1 semantic UI controls & cached location
            let cachedLoc = await self.locationService.cachedLocation()
            var preloadedUI: String? = nil
            if plan.preloadUISnapshot, Permissions.accessibilityGranted() {
                preloadedUI = await self.driver.preloadUISnapshot(preferredTargetApp: self.questionTarget)?.promptSummary(limit: 45)
            }
            let envelope = ContextEnvelope(
                activeAppName: windowCtx?.appName ?? self.questionTarget?.localizedName,
                activeAppBundleID: windowCtx?.bundleID ?? self.questionTarget?.bundleIdentifier,
                activeWindowTitle: windowCtx?.windowTitle,
                windowContext: windowCtx,
                preloadedUISummary: preloadedUI,
                locationSummary: cachedLoc?.displayName,
                temperatureUnit: self.settings.temperatureUnit
            )

            var shot = await capture?.value
            self.driver.setLastScreenshot(shot)

            if shot == nil, !Permissions.screenRecordingGranted(),
               ScreenRouter.obviouslyAboutScreen(t.text) || (plan.attachScreenshot && !Permissions.accessibilityGranted()) {
                self.screenPermissionMissing()
                return
            }

            // 4. Retain speculative screenshot on any visual/canvas/UI-control turn (not just spreadsheets)
            if shot != nil {
                if plan.attachScreenshot {
                    self.overlay.show(.looking(language: language))
                } else {
                    shot = nil
                }
            }

            guard self.turnID == id, !Task.isCancelled else { return }

            await self.runOnlineToolLoop(
                transcript: t, language: language, history: past, shot: shot,
                envelope: envelope, plan: plan, windowContext: windowCtx,
                unclear: unclear, turnID: id, started: turnStarted
            )
        }
    }

    /// Runs Gemini with native Function Calling + Google Search Grounding + multi-turn direct tool execution.
    /// Automatically arms hardware `Esc`/takeover `StopWatcher` during stateful UI control loops.
    private func runOnlineToolLoop(transcript t: Transcript, language: String, history past: [ChatMessage],
                                   shot: Screenshot?, envelope: ContextEnvelope,
                                   plan: TurnRoutingPlan, windowContext: ActiveWindowContext?,
                                   unclear: Bool, turnID id: UInt64, started: ContinuousClock.Instant) async {
        var activeModel = currentGeminiModel()
        var gemini = geminiClient(model: activeModel)
        let baseMessages = PromptBuilder.messages(
            history: past, userText: t.text, languageName: language,
            imageBase64: shot?.base64, placement: .afterImage, unclear: unclear,
            directExecution: true, context: envelope
        )
        let decls = ToolRegistry.geminiFunctionDeclarations(
            weatherEnabled: settings.weatherEnabled,
            screenControlEnabled: true
        )
        var extraTurns: [[String: Any]] = []
        var fullReply = ""
        var splitter = SentenceSplitter()
        var toolCount = 0
        var firstTokenMs: Int?
        var gotAnyText = false
        var permissionStopMessage: String?
        activeToolTakeoverReason = nil
        var lastFailure: String?
        var end = ToolLoopEnd.finished
        defer {
            if self.turnID == id { stopWatcher.stop() }
        }

        let maxToolRounds = 8
        outerLoop: for round in 0..<maxToolRounds {
            guard self.turnID == id, !Task.isCancelled, activeToolTakeoverReason == nil else { return }
            var roundCalls: [ToolCall] = []
            var roundGotOutput = false
            var attempt = 1

            retryLoop: while true {
                do {
                    for try await event in gemini.streamEvents(
                        messages: baseMessages,
                        thinking: GeminiProtocol.defaultThinking,
                        functionDeclarations: decls,
                        enableGoogleSearch: settings.googleSearchGrounding && plan.enableSearchGrounding && round == 0 && extraTurns.isEmpty,
                        extraTurns: extraTurns,
                        maxOutputTokens: GeminiProtocol.toolOutputCap
                    ) {
                        guard self.turnID == id, !Task.isCancelled, activeToolTakeoverReason == nil else { return }
                        roundGotOutput = true
                        switch event {
                        case .text(let piece):
                            if !gotAnyText {
                                gotAnyText = true
                                firstTokenMs = releasedAt.map { Self.ms(ContinuousClock.now - $0) }
                            }
                            fullReply += piece
                            if RepetitionGuard.isLooping(fullReply) {
                                PipLog.info("answer stopped: repetition guard")
                                break
                            }
                            let phase = BubblePhase.answer(text: AnswerText.visible(fullReply), language: language,
                                                           heard: t.text, brain: "online")
                            lastAnswerPhase = phase
                            overlay.show(phase)
                            for s in splitter.consume(piece) { speak(s, languageCode: t.language) }
                        case .functionCall(let call):
                            roundCalls.append(call)
                        }
                    }
                    chooser.recordSuccess()
                    end = .finished
                    break retryLoop
                } catch is CancellationError {
                    return
                } catch {
                    if gotAnyText || round > 0 {
                        PipLog.info("online tool loop ended mid-turn: \(error)")
                        end = .connectionLost
                        break retryLoop
                    }
                    guard let failure = FallbackRule.failure(for: error) else { return }
                    if failure == .quota {
                        chooser.recordModelQuota(activeModel, at: Date())
                        if let next = chooser.availableModel(selected: settings.geminiModel,
                                                             fallbacks: PipSettings.geminiFallbackModels, now: Date()),
                           next != activeModel {
                            PipLog.info("gemini quota used up on \(activeModel); switching to \(next)")
                            activeModel = next
                            gemini = geminiClient(model: next)
                            continue retryLoop
                        }
                    }
                    switch FallbackRule.afterFailure(failure, attempt: attempt, stillOnline: chooseBrain() == .online) {
                    case .retry:
                        PipLog.info("brain=online retry reason=\(failure.logReason) attempt=\(attempt + 1)")
                        attempt += 1
                    case .unavailable(let backoff):
                        let notice: String
                        if case .unavailable(let why) = chooseBrain(), why != "backoff" {
                            notice = OfflineNotice.message(reason: why)
                        } else {
                            notice = OfflineNotice.message(for: failure)
                        }
                        if backoff { chooser.recordFailure(failure, at: Date()) }
                        reportUnavailable(notice, reason: failure.logReason)
                        return
                    case .giveUp:
                        answerTask = nil
                        emitStatus("idle")
                        overlay.show(.message("Gemini didn't answer. Try again in a moment."), hideAfter: 6)
                        return
                    }
                }
            }

            guard roundGotOutput || !roundCalls.isEmpty else { break }
            if roundCalls.isEmpty { break }
            if round == maxToolRounds - 1 { end = .stepLimit }

            // Execute each tool call cleanly through ExecutionPolicy (Tiers 0-3)
            var ranCalls: [ToolCall] = []
            var results: [ToolExecutionResult] = []
            var screenshots: [[String: Any]] = []
            for call in roundCalls {
                guard self.turnID == id, !Task.isCancelled, activeToolTakeoverReason == nil else { return }

                toolCount += 1
                let (result, freshShot) = await executeToolWithPolicy(call, windowContext: windowContext)
                lastFailure = result.succeeded || result.usedFallback ? nil : result.summary
                if let perm = result.missingPermission {
                    handleMissingPermission(perm, summary: result.summary, usedFallback: result.usedFallback)
                    if !result.succeeded && !result.usedFallback {
                        permissionStopMessage = result.summary
                        break outerLoop
                    }
                }
                ranCalls.append(call)
                results.append(result)
                if let freshShot {
                    screenshots.append([
                        "role": "user",
                        "parts": [
                            ["inlineData": ["mimeType": "image/jpeg", "data": freshShot.base64]],
                            ["text": "Fresh screenshot attached after \(call.name)."],
                        ],
                    ])
                }
            }
            extraTurns.append(contentsOf: GeminiProtocol.toolTurns(calls: ranCalls, results: results))
            extraTurns.append(contentsOf: screenshots)
        }

        guard self.turnID == id, activeToolTakeoverReason == nil else { return }

        // Finish turn cleanly
        if let permMsg = permissionStopMessage {
            lastAnswerPhase = .message(permMsg)
            overlay.show(.message(permMsg), hideAfter: 8)
            speak(permMsg, languageCode: t.language)
        } else {
            if let rest = splitter.finish() {
                speak(rest, languageCode: t.language)
            }
            let visible = AnswerText.visible(fullReply)
            if !visible.isEmpty {
                history.record(user: t.text, assistant: visible)
                Task {
                    await companionServer.broadcast(CompanionRPCMessage(type: "status", payload: ["answer": visible]))
                }
            }
            if let note = ToolLoopOutcome.closingMessage(replyText: visible, toolCount: toolCount,
                                                         lastFailure: lastFailure, end: end) {
                lastAnswerPhase = .message(note)
                overlay.show(.message(note), hideAfter: 8)
                speak(note, languageCode: "en")
            }
        }
        PipLog.recordLatency(LatencyRecord(
            timestamp: ISO8601DateFormatter().string(from: Date()),
            turnID: id, brain: "online", language: t.language,
            sttMs: t.ms, firstTokenMs: firstTokenMs,
            totalMs: Self.ms(ContinuousClock.now - started),
            usedScreen: shot != nil, toolCount: toolCount
        ))
        answerTask = nil
        emitStatus(ttsRouter.isSpeaking ? "speaking" : "idle")
        if !ttsRouter.isSpeaking {
            let hideDelay = settings.panelAutoHideSeconds
            overlay.show(lastAnswerPhase ?? .message(""), hideAfter: hideDelay > 0 ? hideDelay : nil)
        }
        return
    }

    /// Evaluates `ExecutionPolicy` (Tier 0–3, context-aware DestructiveActionGate) and runs weather, location, or macOS automation tools.
    private func executeToolWithPolicy(_ call: ToolCall, windowContext: ActiveWindowContext?) async -> (ToolExecutionResult, Screenshot?) {
        overlay.show(.runningTool(name: call.name, detail: call.stringArg("target") ?? call.stringArg("app_name") ?? call.stringArg("city") ?? "Working…"))
        PipLog.info("tool invoke name=\(call.name)")

        if let refusal = await gate(call, windowContext: windowContext) {
            return (refusal, nil)
        }

        // Route weather & location tools to PipServices, settings to UI, OS/UI tools to MacAutomationDriver
        switch ToolName(rawValue: call.name) {
        case .openSettings:
            let rawSection = call.stringArg("section")?.lowercased() ?? "overview"
            let section: ControlCenterSection = switch rawSection {
            case "permissions": .permissions
            case "voice_audio": .voiceAudio
            case "intelligence": .intelligence
            case "appearance": .appearance
            case "diagnostics": .diagnostics
            default: .overview
            }
            onOpenControlCenter?(section)
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                        summary: "Opened Pip Control Center (\(section.rawValue))."), nil)

        case .getCurrentLocation:
            if let loc = await locationService.resolve() {
                let summary = "\(loc.displayName) (lat \(String(format: "%.3f", loc.latitude)), lon \(String(format: "%.3f", loc.longitude)), timezone \(loc.timeZone), source \(loc.source.rawValue))"
                return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true, summary: summary), nil)
            }
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: false,
                                        summary: "Location unavailable. Enable Location Services or IP fallback in Control Center."), nil)

        case .getWeather:
            let city = call.stringArg("city")
            let fallbackLoc = (city == nil || city?.isEmpty == true) ? await locationService.resolve() : nil
            do {
                let snap = try await weatherService.weather(forCity: city, fallbackLocation: fallbackLoc)
                return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                            summary: snap.summary(unit: settings.temperatureUnit)), nil)
            } catch {
                return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: false, summary: "\(error)"), nil)
            }

        default:
            let watcher = self.stopWatcher
            return await driver.execute(call, preferredTargetApp: questionTarget) { body in
                await watcher.releasingEsc(body)
            }
        }
    }

    /// Policy check, the user's approval and the Esc stop switch. Returns why the call must not run, or nil.
    private func gate(_ call: ToolCall, windowContext: ActiveWindowContext?) async -> ToolExecutionResult? {
        let id = turnID
        func refuse(_ why: String, permission: MissingPermissionKind? = nil) -> ToolExecutionResult {
            ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: false,
                                summary: why, missingPermission: permission)
        }
        func evaluate() async -> PolicyVerdict {
            let preflight = await driver.preflightFacts(for: call)
            return ExecutionPolicy.evaluate(call: call, mode: settings.executionMode, windowContext: windowContext,
                                            focusSecurity: preflight.focus, clickedLabel: preflight.clickedLabel)
        }

        var asked = false
        let action = call.stringArg("proposed_action") ?? call.stringArg("target")
            ?? call.stringArg("text").map { ControlText.clip($0, limit: 120) } ?? call.name
        switch await evaluate() {
        case .block(let reason):
            PipLog.info("tool blocked name=\(call.name)")
            return refuse(reason)
        case .requireConfirmation(let reason):
            asked = true
            guard await askConfirmation(title: "Pip needs your OK", reason: reason, action: action) else {
                return refuse("User cancelled this action.")
            }
        case .requirePlanApproval(let reason):
            if let earlier = planApproval.answer(turn: id) {
                guard earlier else { return refuse("User cancelled typing and clicking for this request.") }
            } else {
                asked = true
                let app = windowContext?.appName ?? questionTarget?.localizedName ?? "this app"
                let ok = await askConfirmation(
                    title: "Pip wants to work in \(app)", reason: reason, action: action,
                    note: "Do it covers this request. Sending or deleting still asks. Esc stops.")
                if turnID == id { planApproval.record(ok, turn: id) }
                guard ok else { return refuse("User cancelled typing and clicking for this request.") }
            }
        case .allowDirect:
            break
        }
        guard turnID == id, !Task.isCancelled else { return refuse("Stopped.") }
        // The focused field can change while the panel is open.
        if asked, case .block(let reason) = await evaluate() { return refuse(reason) }

        if ToolName(rawValue: call.name)?.baseTier == .tier2StatefulUI, !stopWatcher.isArmed {
            guard Permissions.accessibilityGranted() else {
                return refuse("I need Accessibility access to control the screen.", permission: .accessibility)
            }
            let armed = stopWatcher.start(allowSecureFallback: true) { [weak self] reason in
                guard let self, self.turnID == id else { return }
                PipLog.info("direct tool loop stopped by user takeover reason=\(reason)")
                self.activeToolTakeoverReason = reason
                self.answerTask?.cancel()
                self.ttsRouter.stop()
                self.overlay.show(.message("Stopped."), hideAfter: 2.5)
                self.emitStatus("idle")
            }
            guard armed else {
                PipLog.error("stop watcher failed to arm; action refused name=\(call.name)")
                return refuse("I didn't do it: the Esc stop switch couldn't turn on.")
            }
        }
        return nil
    }

    private func handleMissingPermission(_ kind: MissingPermissionKind, summary: String, usedFallback: Bool) {
        PipLog.info("missing permission kind=\(kind.rawValue) fallback=\(usedFallback)")
        overlay.show(.message(summary), hideAfter: 7)
        switch kind {
        case .accessibility:
            if !openedAccessibilitySettings {
                openedAccessibilitySettings = true
                Permissions.requestAccessibility()
                if let url = Permissions.accessibilitySettingsURL {
                    NSWorkspace.shared.open(url)
                }
            }
        case .screenRecording:
            if !openedScreenSettings {
                openedScreenSettings = true
                Permissions.requestScreenRecording()
                if let url = Permissions.screenRecordingSettingsURL {
                    NSWorkspace.shared.open(url)
                }
            }
        case .automation:
            if let url = Permissions.automationSettingsURL {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func askConfirmation(title: String, reason: String, action: String,
                                 note: String = "Do it runs this step. Cancel or Esc skips it.") async -> Bool {
        stopWatcher.stop() // otherwise the click or Esc on this panel reads as a takeover
        speak(reason, languageCode: "en")
        return await withCheckedContinuation { cont in
            controlPanel.show(
                title: title,
                lines: [reason, "Action: \(action)"],
                note: note,
                numbered: false
            ) { cont.resume(returning: $0) }
        }
    }

    // MARK: Speculative Capture

    private func startSpeculativeCapture() {
        captureTask?.cancel()

        if let rec = recognizer {
            Task.detached(priority: .utility) { _ = await rec.wakeAsync() }
        }

        guard Permissions.screenRecordingGranted() else {
            if !askedForScreen {
                askedForScreen = true
                Permissions.requestScreenRecording()
            }
            captureTask = nil
            return
        }
        let debugDir: URL? = settings.debugMode ? AppPaths.debugDir() : nil
        let bundleID = Bundle.main.bundleIdentifier ?? "local.pip.Pip"
        captureTask = Task<Screenshot?, Never> {
            try? await ScreenCapturer.captureDisplayUnderCursor(excludingBundleID: bundleID, debugDir: debugDir)
        }
    }

    /// Tells the user Gemini can't answer, aloud and on the panel, and ends the turn.
    private func reportUnavailable(_ message: String, reason: String) {
        PipLog.info("answer unavailable reason=\(reason)")
        answerTask = nil
        lastAnswerPhase = .message(message)
        overlay.show(.message(message), hideAfter: 8)
        speak(message, languageCode: "en")
        emitStatus(ttsRouter.isSpeaking ? "speaking" : "idle")
    }

    func chooseBrain() -> Brain {
        let allowed = settings.allowInternet
        return chooser.choose(internetAllowed: allowed, hasKey: allowed && keyStore.hasKey,
                              networkUp: network.isUp, now: Date())
    }

    var brainStatus: String {
        if chooser.lastFailure == .keyRejected { return "Gemini key not accepted" }
        return chooseBrain() == .online ? "online (Gemini)" : "offline"
    }

    /// The model to ask now: the chosen one, or the first fallback whose quota isn't used up.
    private func currentGeminiModel() -> String {
        chooser.availableModel(selected: settings.geminiModel, fallbacks: PipSettings.geminiFallbackModels, now: Date())
            ?? settings.geminiModel
    }

    private func geminiClient(model: String? = nil) -> GeminiClient {
        let ks = self.keyStore
        let s = self.settings
        let chosen = model ?? currentGeminiModel()
        return GeminiClient(model: chosen, key: { ks.load() },
                            internetAllowed: { s.allowInternet },
                            session: geminiSession, usageSink: UsageStore.shared)
    }

    private func interruptTurn() {
        sttTask?.cancel(); sttTask = nil
        answerTask?.cancel(); answerTask = nil
        captureTask?.cancel(); captureTask = nil
        isTranscribing = false
        ttsRouter.stop()
        ttsRouter.setDuckingGain(1.0, rampMs: 0)
        stopWatcher.stop()
        Task { await wakeDetector?.setTTSActive(false) }
    }

    private func speak(_ piece: String, languageCode: String) {
        let clean = AnswerText.spoken(piece)
        guard !clean.isEmpty else { return }
        echoGuard.recordSpoken(clean, at: Date())
        ttsRouter.enqueue(clean, languageCode: languageCode)
    }

    private func screenPermissionMissing() {
        answerTask = nil
        emitStatus("idle")
        overlay.show(.message("Screen Recording is off. Open Control Center → Permissions to enable it."), hideAfter: 8)
        if !openedScreenSettings, let url = Permissions.screenRecordingSettingsURL {
            openedScreenSettings = true
            NSWorkspace.shared.open(url)
        }
    }

    private func emitStatus(_ state: String) {
        lastState = state
        let keyLabel = activeHotkey?.displayName ?? "none"
        onStatusChanged?(state, keyLabel, brainStatus)
    }

    nonisolated private static func ms(_ d: Duration) -> Int {
        Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    nonisolated private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.string(from: Date())
    }
}
