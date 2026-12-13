import AppKit
import PipCore
import SwiftUI

/// What the bubble shows.
enum BubblePhase: Equatable {
    case listening
    case transcribing
    case heard(text: String, language: String)
    case thinking(language: String)
    case looking(language: String)
    /// `brain` is "online" or "local": which model is answering.
    case answer(text: String, language: String, heard: String, brain: String)
    case message(String)
    /// A control run in progress: step `step` of `total`.
    case working(step: Int, total: Int, label: String)
}

final class BubbleModel: ObservableObject {
    @Published var phase: BubblePhase = .listening
    @Published var level: Float = 0
    /// Lines of answer text that fit on the cursor's screen (set before each layout).
    @Published var maxAnswerLines = BubblePlacement.minAnswerLines
}

struct BubbleView: View {
    @ObservedObject var model: BubbleModel

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            icon.frame(width: 18, height: 18)
            content
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        // Answers keep one width while they stream in, so the bubble only grows downwards.
        .frame(minWidth: isWide ? 360 : nil, maxWidth: 360, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.15)))
    }

    private var isWide: Bool {
        switch model.phase {
        case .answer, .heard: return true
        default: return false
        }
    }

    @ViewBuilder private var icon: some View {
        switch model.phase {
        case .listening: Image(systemName: "waveform").foregroundStyle(.red)
        case .transcribing: ProgressView().controlSize(.small)
        case .heard: Image(systemName: "text.bubble").foregroundStyle(.blue)
        case .thinking, .looking: ProgressView().controlSize(.small)
        case .answer: Image(systemName: "sparkles").foregroundStyle(.purple)
        case .message: Image(systemName: "info.circle").foregroundStyle(.secondary)
        case .working: Image(systemName: "gearshape").foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .listening:
            VStack(alignment: .leading, spacing: 6) {
                Text("Listening…").font(.system(size: 13, weight: .semibold))
                LevelBar(level: model.level)
            }
        case .transcribing:
            Text("Transcribing…").font(.system(size: 13, weight: .semibold))
        case .heard(let text, let language):
            VStack(alignment: .leading, spacing: 3) {
                Text("Heard · \(language)").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                Text(text).font(.system(size: 14)).lineLimit(4).fixedSize(horizontal: false, vertical: true)
            }
        case .thinking(let language):
            VStack(alignment: .leading, spacing: 3) {
                Text("Thinking… · \(language)").font(.system(size: 13, weight: .semibold))
            }
        case .looking(let language):
            Text("Looking at your screen… · \(language)").font(.system(size: 13, weight: .semibold))
        case .answer(let text, let language, let heard, let brain):
            VStack(alignment: .leading, spacing: 3) {
                Text("Pip · \(language) · \(brain)").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                // What Pip heard, so a misheard question is easy to spot.
                Text("You: “\(heard)”").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                Text(AnswerText.display(text)).font(.system(size: 14)).lineLimit(model.maxAnswerLines)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .message(let text):
            Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
        case .working(let step, let total, let label):
            Text("Step \(step) of \(total) · \(ControlText.clip(label, limit: 60)) · Esc to stop")
                .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct LevelBar: View {
    let level: Float
    var body: some View {
        // RMS of speech is ~0.01–0.1; scale so normal talking fills about half the bar.
        let fill = CGFloat(min(1, max(0.03, Double(level) * 12)))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.secondary.opacity(0.25))
                Capsule().fill(.red.opacity(0.8)).frame(width: geo.size.width * fill)
            }
        }
        .frame(width: 140, height: 4)
        .animation(.linear(duration: 0.08), value: fill)
    }
}

/// A click-through bubble that follows the cursor. Never takes focus, appears on every Space
/// and over full-screen apps. Moves on every mouse event (not on a timer), and changes size and
/// position in one step, so it doesn't stutter or jump while the cursor moves or text streams in.
final class OverlayController {
    private let model = BubbleModel()
    private let panel: NSPanel
    private let host: NSHostingView<BubbleView>
    private var levelTimer: Timer?
    private var mouseMonitors: [Any] = []
    private var hideWork: DispatchWorkItem?
    private var side = BubblePlacement.Side(left: false, above: false)
    /// Polled while listening, for the level bar.
    var levelProvider: () -> Float = { 0 }

    init() {
        host = NSHostingView(rootView: BubbleView(model: model))
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 50),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.contentView = host
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    var isVisible: Bool { panel.isVisible }

    var frameDescription: String {
        let f = panel.frame
        let m = NSEvent.mouseLocation
        return "(\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height))) visible=\(panel.isVisible) "
            + "onScreen=\(panel.occlusionState.contains(.visible)) mouse=(\(Int(m.x)),\(Int(m.y)))"
    }

    /// Shows `phase`; hides after `hideAfter` seconds if given (a later show cancels that).
    func show(_ phase: BubblePhase, hideAfter: TimeInterval? = nil) {
        hideWork?.cancel()
        hideWork = nil
        if model.phase != phase { model.phase = phase }
        if phase != .listening { model.level = 0 }
        updateLevelTimer()
        let lines = Self.answerLinesForCursorScreen()
        if model.maxAnswerLines != lines { model.maxAnswerLines = lines }
        host.layoutSubtreeIfNeeded()
        place(size: host.fittingSize)
        if !panel.isVisible {
            panel.orderFrontRegardless()
            startFollowing()
        }
        if let hideAfter {
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter, execute: work)
        }
    }

    /// How many 14-point lines fit on the screen the cursor is on.
    private static func answerLinesForCursorScreen() -> Int {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let lineHeight = NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 14))
        return BubblePlacement.maxAnswerLines(visibleHeight: screen?.visibleFrame.height ?? 0, lineHeight: lineHeight)
    }

    func hide() {
        hideWork?.cancel()
        hideWork = nil
        stopFollowing()
        levelTimer?.invalidate()
        levelTimer = nil
        panel.orderOut(nil)
    }

    /// Follows the cursor on mouse events. Global monitors get mouse moves from other apps
    /// without any permission (only key events need Accessibility); the local one covers Pip's menu.
    private func startFollowing() {
        stopFollowing()
        let kinds: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: kinds, handler: { [weak self] _ in self?.place() }) {
            mouseMonitors.append(g)
        }
        if let l = NSEvent.addLocalMonitorForEvents(matching: kinds, handler: { [weak self] e in self?.place(); return e }) {
            mouseMonitors.append(l)
        }
    }

    private func stopFollowing() {
        mouseMonitors.forEach(NSEvent.removeMonitor)
        mouseMonitors.removeAll()
    }

    /// The level bar is the only thing that needs a timer, and only while listening.
    private func updateLevelTimer() {
        if model.phase == .listening {
            guard levelTimer == nil else { return }
            let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.model.level = self.levelProvider()
            }
            RunLoop.main.add(t, forMode: .common)
            levelTimer = t
        } else {
            levelTimer?.invalidate()
            levelTimer = nil
        }
    }

    /// Puts the bubble next to the cursor with one frame change (size and origin together).
    private func place(size: CGSize? = nil) {
        let size = size ?? panel.frame.size
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let placed = BubblePlacement.place(mouse: mouse, size: size, visibleFrame: visible, previous: side)
        side = placed.side
        let target = NSRect(origin: placed.origin, size: size).integral
        guard target != panel.frame else { return }
        let resized = target.size != panel.frame.size
        panel.setFrame(target, display: resized)
        if resized { panel.invalidateShadow() }
    }
}
