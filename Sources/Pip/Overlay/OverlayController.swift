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
    case answer(text: String, language: String)
    case message(String)
}

final class BubbleModel: ObservableObject {
    @Published var phase: BubblePhase = .listening
    @Published var level: Float = 0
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
        .frame(maxWidth: 360, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.15)))
    }

    @ViewBuilder private var icon: some View {
        switch model.phase {
        case .listening: Image(systemName: "waveform").foregroundStyle(.red)
        case .transcribing: ProgressView().controlSize(.small)
        case .heard: Image(systemName: "text.bubble").foregroundStyle(.blue)
        case .thinking, .looking: ProgressView().controlSize(.small)
        case .answer: Image(systemName: "sparkles").foregroundStyle(.purple)
        case .message: Image(systemName: "info.circle").foregroundStyle(.secondary)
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
        case .answer(let text, let language):
            VStack(alignment: .leading, spacing: 3) {
                Text("Pip · \(language)").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                Text(text).font(.system(size: 14)).lineLimit(10).fixedSize(horizontal: false, vertical: true)
            }
        case .message(let text):
            Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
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
/// and over full-screen apps.
final class OverlayController {
    private let model = BubbleModel()
    private let panel: NSPanel
    private let host: NSHostingView<BubbleView>
    private var timer: Timer?
    private var hideWork: DispatchWorkItem?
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
        model.phase = phase
        if phase != .listening { model.level = 0 }
        resizeAndPlace()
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

    func hide() {
        hideWork?.cancel()
        hideWork = nil
        timer?.invalidate()
        timer = nil
        panel.orderOut(nil)
    }

    private func startFollowing() {
        timer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.model.phase == .listening { self.model.level = self.levelProvider() }
            self.place()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func resizeAndPlace() {
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        panel.setContentSize(size)
        place()
    }

    private func place() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        let origin = BubblePlacement.origin(mouse: mouse, size: panel.frame.size, visibleFrame: frame)
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }
}
