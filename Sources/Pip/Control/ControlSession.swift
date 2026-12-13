import AppKit
import Carbon.HIToolbox
import PipCore
import PipEngine

/// One approved plan carried out on screen: screenshot → Gemini picks one action → Pip's own rules
/// check it → Pip performs it → repeat, until done, an ask the user declines, or a stop.
///
/// Stops (Esc, Pip's hotkey, a key or click of the user's, Cancel, internet off, a Gemini error) all go
/// through `end`, which marks the run stopped, cancels the loop task (that also cancels the Gemini request
/// in flight and the typing in progress), removes the stop watcher, closes a panel that is up and calls
/// `onEnd` once. The loop re-checks `run.isStopped` after every await, so nothing is performed or logged
/// as an action after a stop. Logs never hold typed or pasted text, the screenshot or the key.
@MainActor
final class ControlSession {
    nonisolated static let settle: Duration = .milliseconds(700)
    nonisolated static let requestTimeout: Duration = .seconds(30)
    nonisolated static let quotaWait: Duration = .seconds(15)
    /// After bringing the target app back to the front, before acting in it.
    nonisolated static let activateWait: Duration = .milliseconds(300)

    private let plan: ControlPlan
    private let languageName: String
    private let target: NSRunningApplication
    private let gemini: GeminiClient
    private let controller: MacController
    private let watcher: StopWatcher
    private let overlay: OverlayController
    private let panel: ApprovalPanelController
    private let bundleID: String
    private let debugDir: () -> URL?
    private let speak: (String) -> Void
    private let onEnd: (String) -> Void

    private var run = ControlRun()
    private var loopTask: Task<Void, Never>?
    private var started = false
    private var ended = false
    /// promptDescription of every performed action, for the model's "Done so far" list.
    private var done: [String] = []
    /// A model `ask` the user approved; goes into the next request only.
    private var approvedReason: String?
    /// A point on the display the target app's front window was on at the start; fixed for the run.
    private var anchor: CGPoint = .zero

    init(plan: ControlPlan, languageName: String, target: NSRunningApplication, gemini: GeminiClient,
         controller: MacController, watcher: StopWatcher, overlay: OverlayController,
         panel: ApprovalPanelController, bundleID: String, debugDir: @escaping () -> URL?,
         speak: @escaping (String) -> Void, onEnd: @escaping (String) -> Void) {
        self.plan = plan
        self.languageName = languageName
        self.target = target
        self.gemini = gemini
        self.controller = controller
        self.watcher = watcher
        self.overlay = overlay
        self.panel = panel
        self.bundleID = bundleID
        self.debugDir = debugDir
        self.speak = speak
        self.onEnd = onEnd
    }

    var isRunning: Bool { started && !ended }

    func start() {
        guard !started else { return }
        started = true
        guard startWatcher() else {
            let secure = IsSecureEventInputEnabled()
            PipLog.info("control not started reason=no-stop-watcher secure_input=\(secure)")
            end(secure ? "Secure input is on (a password field may be active), so I can't watch for the stop key and won't start."
                       : "I can't watch for the stop key (Accessibility is off, or another app holds Esc), so I won't start.")
            return
        }
        PipLog.info("control start steps=\(plan.steps.count)")
        target.activate()
        let manual = controller.enableAccessibility(pid: target.processIdentifier)
        PipLog.info("control manualAX app=\(target.bundleIdentifier ?? "-") result=\(manual.rawValue)")
        anchor = controller.frontWindowCenter(pid: target.processIdentifier) ?? CGEvent(source: nil)?.location ?? .zero
        loopTask = Task { [weak self] in await self?.loop() }
    }

    /// A stop from outside the loop: the stop watcher, the hotkey, Cancel, internet off, offline.
    func stop(_ reason: String) {
        guard isRunning else { return }
        PipLog.info("control stop reason=\(reason) actions=\(run.performed)")
        end(ControlTurn.stopMessage(reason: reason, performed: run.performed))
    }

    // MARK: Loop

    private func loop() async {
        try? await Task.sleep(for: Self.activateWait)
        while !run.isStopped {
            showWorking()
            let shot: Screenshot
            do {
                shot = try await ScreenCapturer.captureDisplay(containing: anchor, excludingBundleID: bundleID,
                                                               debugDir: debugDir())
            } catch {
                guard !run.isStopped else { return }
                PipLog.error("control capture failed: \(error)")
                finish(reason: "capture", message: "I couldn't take a screenshot, so I stopped after \(ControlTurn.actions(run.performed)).")
                return
            }
            guard !run.isStopped else { return }

            let base = ControlPrompt.messages(plan: plan, done: done, approvedReason: approvedReason,
                                              screenshotBase64: shot.base64, languageName: languageName)
            approvedReason = nil
            guard let action = await nextAction(base), !run.isStopped else { return }

            switch run.check(action, facts: facts(for: action, shot: shot)) {
            case .perform:
                await perform(action, shot: shot)
            case .askUser(let reason):
                if case .ask = action {
                    // The model asked: on Do it the next request says the user approved this reason.
                    guard await askUser(reason: reason, pending: nil) else { return }
                    approvedReason = ControlText.clip(reason)
                    continue
                }
                // Pip's own check asked: on Do it the facts are read again. A reason the user hasn't seen yet
                // (a risky label that was behind "Another app is in front.") gets one more ask; a stop rule or
                // the target app still not in front stops; otherwise this exact action runs. At most one
                // extra ask per action (`ControlTurn.afterApproval`), so this can't loop.
                guard await askUser(reason: reason, pending: action) else { return }
                var approved = reason
                var reasked = false
                recheck: while true {
                    let now = facts(for: action, shot: shot)
                    switch ControlTurn.afterApproval(approved: approved, reasked: reasked,
                                                     frontmostIsTarget: now.frontmostIsTarget,
                                                     recheck: run.check(action, facts: now),
                                                     performed: run.performed) {
                    case .perform:
                        break recheck
                    case .ask(let newReason):
                        approved = newReason
                        reasked = true
                        guard await askUser(reason: newReason, pending: action) else { return }
                    case .stop(let why, let message):
                        finish(reason: why, message: message)
                        return
                    }
                }
                await perform(action, shot: shot)
            case .stop(let message):
                finish(reason: "check", message: message)
                return
            case .finish(let summary):
                PipLog.info("control done actions=\(run.performed)")
                end(ControlTurn.summary(summary))
                return
            }
            guard !run.isStopped else { return }
            try? await Task.sleep(for: Self.settle)
        }
    }

    private func showWorking() {
        let w = ControlTurn.working(performed: run.performed, steps: plan.steps)
        overlay.show(.working(step: w.step, total: plan.steps.count, label: w.label))
    }

    /// Asks Gemini for the next action: one wait-and-retry on the free-tier limit, one retry with
    /// "Reply with one JSON object only." on an unparsable reply. Nil when the run has ended (or was stopped).
    private func nextAction(_ base: [ChatMessage]) async -> ControlAction? {
        var messages = base
        var waitedForQuota = false
        var retriedParse = false
        while true {
            let reply: String
            do {
                reply = try await Self.request(gemini, messages)
            } catch {
                guard !run.isStopped, !(error is CancellationError) else { return nil }
                let reason = ControlTurn.stopReason(for: error)
                if reason == "quota", !waitedForQuota {
                    waitedForQuota = true
                    PipLog.info("control quota wait \(Self.quotaWait.components.seconds)s step=\(run.performed + 1)")
                    overlay.show(.message("Waiting for Gemini's free limit…"))
                    try? await Task.sleep(for: Self.quotaWait)
                    guard !run.isStopped else { return nil }
                    showWorking()
                    continue
                }
                finish(reason: reason, message: ControlTurn.stopMessage(reason: reason, performed: run.performed))
                return nil
            }
            guard !run.isStopped else { return nil }
            if let action = ControlProtocol.action(fromReply: reply) { return action }
            PipLog.info("control unparsable reply len=\(reply.count) step=\(run.performed + 1) retried=\(retriedParse)")
            if retriedParse {
                finish(reason: "unparsable", message: "I couldn't understand the next step.")
                return nil
            }
            retriedParse = true
            messages = ControlTurn.retryMessages(base, badReply: reply)
        }
    }

    /// The whole reply (the stream joined), or `GeminiError.failure(.timeout)` after `requestTimeout`.
    /// Cancelling the calling task cancels the request.
    nonisolated private static func request(_ gemini: GeminiClient, _ messages: [ChatMessage]) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                var reply = ""
                for try await piece in gemini.stream(messages: messages, thinking: GeminiProtocol.defaultThinking) {
                    reply += piece
                }
                return reply
            }
            group.addTask {
                try await Task.sleep(for: requestTimeout)
                throw GeminiError.failure(.timeout)
            }
            defer { group.cancelAll() }
            return try await group.next() ?? ""
        }
    }

    /// What Pip sees just before an action: the front app, a password field for anything that types,
    /// the label under a click point (mapped through the screenshot's display bounds).
    private func facts(for action: ControlAction, shot: Screenshot) -> ControlFacts {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier
        var secure = false
        var label: String?
        switch action {
        case .type, .paste, .keys:
            secure = controller.focusedElementIsSecure()
        case .click(let a, let b):
            label = controller.label(at: screenPoint(a, b, shot))
        default:
            break
        }
        return ControlFacts(frontmostIsTarget: front, focusedIsSecure: secure, labelAtClick: label)
    }

    private func screenPoint(_ a: Double, _ b: Double, _ shot: Screenshot) -> CGPoint {
        ControlPoint.screenPoint((a, b), order: ControlPoint.order, displayBounds: shot.displayBounds)
    }

    /// Counts and logs the action, then performs it. The log line comes first with no await in between,
    /// so an action is never logged after a stop; typing in progress ends when the loop task is cancelled.
    private func perform(_ action: ControlAction, shot: Screenshot) async {
        guard !run.isStopped else { return }
        switch action {
        case .done, .ask: return
        default: break
        }
        run.recordPerformed(action)
        done.append(action.promptDescription)
        let n = run.performed
        switch action {
        case .keys(let combo):
            PipLog.info("control action #\(n) \(action.logDescription)")
            if combo.key == "escape", combo.modifiers.isEmpty {
                // Pip's own Esc must reach the app, not stop the run: the watcher lets go of Esc around it.
                await watcher.releasingEsc { controller.press(combo) }
            } else {
                controller.press(combo)
            }
        case .type(let text):
            PipLog.info("control action #\(n) \(action.logDescription)")
            await controller.type(text)
        case .paste(let text):
            PipLog.info("control action #\(n) \(action.logDescription)")
            await controller.paste(text)   // restores the clipboard itself, also when cut short
        case .click(let a, let b):
            let p = screenPoint(a, b, shot)
            PipLog.info("control action #\(n) \(action.logDescription) at=(\(Int(p.x.rounded())),\(Int(p.y.rounded())))")
            controller.click(at: p)
        case .scroll(let direction, let amount):
            PipLog.info("control action #\(n) \(action.logDescription)")
            controller.scroll(direction, amount)
        case .done, .ask:
            break
        }
    }

    // MARK: Asking again

    /// Shows the panel with the reason (spoken too). The stop watcher is off while it is up, so clicking
    /// Do it doesn't count as the user taking over; Esc on the panel means Cancel. On Do it: the watcher
    /// comes back and the target app is brought to the front. False when the run ended.
    private func askUser(reason: String, pending: ControlAction?) async -> Bool {
        watcher.stop()
        PipLog.info("control ask by=\(pending == nil ? "model" : "check") step=\(run.performed + 1)")
        speak(ControlText.clip(reason))
        let approved = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            panel.show(title: "Pip needs your OK", lines: ControlTurn.askLines(reason: reason, pending: pending),
                       note: "Do it continues. Cancel stops.", numbered: false) { c.resume(returning: $0) }
        }
        guard !run.isStopped else { return false }
        guard approved else {
            stop("cancelled")
            return false
        }
        guard startWatcher() else {
            finish(reason: "no-stop-watcher", message: "I can't watch for the stop key anymore, so I stopped after \(ControlTurn.actions(run.performed)).")
            return false
        }
        target.activate()
        try? await Task.sleep(for: Self.activateWait)
        return !run.isStopped
    }

    private func startWatcher() -> Bool {
        watcher.start { [weak self] reason in self?.stop(reason) }
    }

    // MARK: Ending

    /// An end decided inside the loop (a rule, an error): logs the reason, then ends with `message`.
    private func finish(reason: String, message: String) {
        guard isRunning else { return }
        PipLog.info("control stop reason=\(reason) actions=\(run.performed)")
        end(message)
    }

    private func end(_ message: String) {
        guard !ended else { return }
        ended = true
        run.stop()
        loopTask?.cancel()
        watcher.stop()
        panel.close()   // an ask still up answers No; `ended` keeps that from ending twice
        onEnd(message)
    }
}
