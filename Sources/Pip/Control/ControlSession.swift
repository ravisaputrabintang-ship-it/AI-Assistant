import AppKit
import Carbon.HIToolbox
import PipCore
import PipEngine
import PipUI

/// One approved multi-step plan carried out on screen using off-main-thread Accessibility checks,
/// Gemini vision + keyboard-first actions, and `StopWatcher` takeover protection.
@MainActor
final class ControlSession {
    nonisolated static let settle: Duration = .milliseconds(550)
    nonisolated static let requestTimeout: Duration = .seconds(30)
    nonisolated static let quotaWait: Duration = .seconds(15)
    nonisolated static let activateWait: Duration = .milliseconds(300)

    private let plan: ControlPlan
    private let languageName: String
    private var target: NSRunningApplication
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
    private var done: [String] = []
    private var approvedReason: String?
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
            end(secure ? (ControlRules.secureMessage(.secureInputOn) ?? "")
                       : "I can't watch for the stop key (Accessibility is off, or another app holds Esc), so I won't start.")
            return
        }
        PipLog.info("control start steps=\(plan.steps.count)")
        target.activate()
        loopTask = Task { [weak self] in
            guard let self else { return }
            let manual = await self.controller.enableAccessibilityAsync(pid: self.target.processIdentifier)
            PipLog.info("control manualAX app=\(self.target.bundleIdentifier ?? "-") result=\(manual.rawValue)")
            self.anchor = await self.controller.frontWindowCenterAsync(pid: self.target.processIdentifier)
                ?? CGEvent(source: nil)?.location ?? .zero
            await self.loop()
        }
    }

    func stop(_ reason: String) {
        guard isRunning else { return }
        PipLog.info("control stop reason=\(reason) actions=\(run.performed)")
        end(ControlTurn.stopMessage(reason: reason, performed: run.performed))
    }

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

            let currentFacts = await facts(for: action, shot: shot)
            switch run.check(action, facts: currentFacts) {
            case .perform:
                await perform(action, shot: shot)
            case .askUser(let reason):
                if case .ask = action {
                    guard await askUser(reason: reason, pending: nil) else { return }
                    approvedReason = ControlText.clip(reason)
                    continue
                }
                guard await askUser(reason: reason, pending: action) else { return }
                var approved = reason
                var reasked = false
                recheck: while true {
                    let now = await facts(for: action, shot: shot)
                    switch ControlTurn.afterApproval(approved: approved, reasked: reasked,
                                                     frontmostIsTarget: now.frontmostIsTarget,
                                                     recheck: run.check(action, facts: now),
                                                     performed: run.performed) {
                    case .perform: break recheck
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
            if retriedParse {
                finish(reason: "unparsable", message: "I couldn't understand the next step.")
                return nil
            }
            retriedParse = true
            messages = ControlTurn.retryMessages(base, badReply: reply)
        }
    }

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

    private func facts(for action: ControlAction, shot: Screenshot) async -> ControlFacts {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier
        var focus = FocusSecurity.notSecure
        var label: String?
        switch action {
        case .type, .paste, .keys:
            focus = await controller.focusSecurityAsync()
        case .click(let a, let b, _):
            label = await controller.labelAsync(at: screenPoint(a, b, shot))
        default:
            break
        }
        return ControlFacts(frontmostIsTarget: front, focus: focus, labelAtClick: label)
    }

    private func screenPoint(_ a: Double, _ b: Double, _ shot: Screenshot) -> CGPoint {
        ControlPoint.screenPoint((a, b), order: ControlPoint.order, displayBounds: shot.displayBounds)
    }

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
                await watcher.releasingEsc { controller.press(combo) }
            } else {
                controller.press(combo)
            }
        case .type(let text):
            PipLog.info("control action #\(n) \(action.logDescription)")
            await controller.type(text)
        case .paste(let text):
            PipLog.info("control action #\(n) \(action.logDescription)")
            await controller.paste(text)
        case .click(let a, let b, _):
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

    private func askUser(reason: String, pending: ControlAction?) async -> Bool {
        watcher.stop()
        speak(ControlText.clip(reason))
        let approved = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            panel.show(title: "Pip needs your OK", lines: ControlTurn.askLines(reason: reason, pending: pending),
                       note: "Do it continues. Cancel stops.", numbered: false) { c.resume(returning: $0) }
        }
        guard !run.isStopped else { return false }
        guard approved else { stop("cancelled"); return false }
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
        panel.close()
        onEnd(message)
    }
}
