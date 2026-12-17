import AppKit
import PipCore
import PipPlatformMac
import PipServices
import SwiftUI

/// Visual phase shown inside Pip's stationary anchored Output Panel.
public enum BubblePhase: Equatable, Sendable {
    case listening(wakePhrase: String? = nil)
    case transcribing
    case heard(text: String, language: String)
    case thinking(language: String)
    case looking(language: String)
    case runningTool(name: String, detail: String)
    case answer(text: String, language: String, heard: String, brain: String)
    case message(String)
    case working(step: Int, total: Int, label: String)
}

@MainActor
public final class OutputPanelModel: ObservableObject {
    @Published public var phase: BubblePhase = .listening()
    @Published public var level: Float = 0
    @Published public var maxAnswerLines: Int = BubblePlacement.minAnswerLines
    @Published public var themeChoice: PipThemeChoice = .pipGold
    @Published public var customAccentHex: String = "#3B82F6"
    @Published public var fontSize: Double = 14.0
    @Published public var opacity: Double = 0.96
    @Published public var wakeWordActive: Bool = false
    @Published public var isPinned: Bool = false
    @Published public var copiedFlash: Bool = false
    @Published public var insertedFlash: Bool = false
}

extension PipRGB {
    var swiftUIColor: Color { Color(red: r, green: g, blue: b, opacity: a) }
}

private struct OutputPanelView: View {
    @ObservedObject var model: OutputPanelModel
    @Environment(\.colorScheme) private var colorScheme
    let onCopy: (String) -> Void
    let onInsert: (String) -> Void
    let onTogglePin: () -> Void
    let onStop: () -> Void
    let onDismiss: () -> Void
    let onOpenControlCenter: () -> Void

    private var palette: PipThemePalette {
        PipThemePalette.palette(for: model.themeChoice, systemIsDark: colorScheme == .dark, customAccentHex: model.customAccentHex)
    }

    private var isWide: Bool {
        switch model.phase {
        case .answer, .heard, .working, .runningTool: return true
        default: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                statusIcon.frame(width: 18, height: 18).padding(.top, 2)
                mainContent
                Spacer(minLength: 4)
                headerControls
            }
            if case .answer(let text, _, _, _) = model.phase, !text.isEmpty {
                actionBar(for: text)
            } else if case .message(let text) = model.phase, text.count > 80 {
                actionBar(for: text)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(minWidth: isWide ? 400 : 250, maxWidth: 440, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(palette.background.swiftUIColor.opacity(model.opacity),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.border.swiftUIColor, lineWidth: palette.borderWidth)
        )
        .overlay(alignment: .topLeading) {
            if palette.usesCrownAccent {
                Image(systemName: "crown.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(Color(red: 0.96, green: 0.72, blue: 0.10))
                    .rotationEffect(.degrees(-14))
                    .offset(x: -5, y: -11)
            }
        }
        .padding(.top, palette.usesCrownAccent ? 12 : 4)
        .padding(.horizontal, 6)
        .padding(.bottom, 6)
    }

    @ViewBuilder private var statusIcon: some View {
        switch model.phase {
        case .listening: Image(systemName: "waveform").foregroundStyle(.red)
        case .transcribing, .thinking, .looking: ProgressView().controlSize(.small)
        case .heard: Image(systemName: "text.bubble.fill").foregroundStyle(palette.accent.swiftUIColor)
        case .runningTool: Image(systemName: "bolt.fill").foregroundStyle(.orange)
        case .answer: Image(systemName: "sparkles").foregroundStyle(palette.accent.swiftUIColor)
        case .message: Image(systemName: "info.circle.fill").foregroundStyle(palette.secondaryText.swiftUIColor)
        case .working: Image(systemName: "gearshape.fill").foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var mainContent: some View {
        switch model.phase {
        case .listening(let wake):
            VStack(alignment: .leading, spacing: 6) {
                Text(wake.map { "Listening (\($0))…" } ?? "Listening…")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.primaryText.swiftUIColor)
                HUDLevelBar(level: model.level, tint: palette.accent.swiftUIColor)
            }
        case .transcribing:
            Text("Transcribing…")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.primaryText.swiftUIColor)
        case .heard(let text, let language):
            VStack(alignment: .leading, spacing: 3) {
                Text("Heard · \(language)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.secondaryText.swiftUIColor)
                Text(text)
                    .font(.system(size: model.fontSize))
                    .foregroundStyle(palette.primaryText.swiftUIColor)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .thinking(let language):
            Text("Thinking… · \(language)")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.primaryText.swiftUIColor)
        case .looking(let language):
            Text("Inspecting screen… · \(language)")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.primaryText.swiftUIColor)
        case .runningTool(let name, let detail):
            VStack(alignment: .leading, spacing: 2) {
                Text("Executing · \(name)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.secondaryText.swiftUIColor)
                Text(ControlText.clip(detail, limit: 90))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.primaryText.swiftUIColor)
            }
        case .answer(let text, let language, let heard, let brain):
            VStack(alignment: .leading, spacing: 4) {
                Text("Pip · \(language) · \(brain)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.secondaryText.swiftUIColor)
                if !heard.isEmpty {
                    Text("You: “\(heard)”")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.secondaryText.swiftUIColor)
                        .lineLimit(2)
                }
                ScrollView(.vertical) {
                    Text(AnswerText.display(text))
                        .font(.system(size: model.fontSize))
                        .foregroundStyle(palette.primaryText.swiftUIColor)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 260)
            }
        case .message(let text):
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(palette.primaryText.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)
        case .working(let step, let total, let label):
            HStack(spacing: 8) {
                Text("Step \(step)/\(total) · \(ControlText.clip(label, limit: 58))")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.primaryText.swiftUIColor)
                Button("Stop (Esc)", action: onStop)
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(palette.accent.swiftUIColor))
                    .foregroundStyle(palette.accentForeground.swiftUIColor)
                    .buttonStyle(.plain)
            }
        }
    }

    private var headerControls: some View {
        HStack(spacing: 6) {
            Button(action: onTogglePin) {
                Image(systemName: model.isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(model.isPinned ? palette.accent.swiftUIColor : palette.secondaryText.swiftUIColor)
            }
            .buttonStyle(.plain)
            .help(model.isPinned ? "Unpin Panel (Return to Anchor)" : "Pin Panel Position")

            Button(action: onOpenControlCenter) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.secondaryText.swiftUIColor)
            }
            .buttonStyle(.plain)
            .help("Open Control Center")

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.secondaryText.swiftUIColor)
            }
            .buttonStyle(.plain)
            .help("Hide Panel")
        }
    }

    private func actionBar(for text: String) -> some View {
        HStack(spacing: 8) {
            pillButton(icon: model.copiedFlash ? "checkmark" : "doc.on.doc",
                       label: model.copiedFlash ? "Copied to Clipboard" : "Copy") {
                onCopy(text)
            }
            pillButton(icon: model.insertedFlash ? "checkmark" : "text.insert",
                       label: model.insertedFlash ? "Inserted" : "Insert into App") {
                onInsert(text)
            }
            Spacer()
        }
        .padding(.top, 2)
    }

    private func pillButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                Text(label).font(.system(size: 11, weight: .semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(palette.accent.swiftUIColor))
            .foregroundStyle(palette.accentForeground.swiftUIColor)
        }
        .buttonStyle(.plain)
    }
}

private struct HUDLevelBar: View {
    let level: Float
    let tint: Color

    var body: some View {
        let fill = CGFloat(min(1, max(0.04, Double(level) * 12)))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.secondary.opacity(0.25))
                Capsule().fill(tint).frame(width: geo.size.width * fill)
            }
        }
        .frame(width: 150, height: 4)
        .animation(.linear(duration: 0.08), value: fill)
    }
}

/// Non-activating NSPanel that accepts first-mouse clicks on its interactive controls (Copy, Insert, Stop)
/// while NEVER stealing keyboard focus from the user's active document/editor.
private final class NonActivatingInteractivePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class InteractiveHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Stationary anchored, interactive, non-activating HUD Output Panel (replaces cursor-chasing OverlayController).
/// Also debounces streamed layout updates at 30 Hz and caches font metrics (zero per-token `NSLayoutManager` allocs).
@MainActor
public final class OverlayController {
    private let model = OutputPanelModel()
    private let panel: NonActivatingInteractivePanel
    private let host: InteractiveHostingView<OutputPanelView>
    private var levelTimer: Timer?
    private var mouseMonitors: [Any] = []
    private var moveToken: MoveObserverToken?
    private var hideWork: DispatchWorkItem?
    private var pendingLayoutWork: DispatchWorkItem?
    private var side = BubblePlacement.Side(left: false, above: false)
    private var cachedLineHeight: CGFloat = 18
    private var isProgrammaticMove = false

    public var levelProvider: () -> Float = { 0 }
    public var settingsProvider: () -> PipSettings = { PipSettings() }
    public var onInsertRequested: ((String) -> Void)?
    public var onStopRequested: (() -> Void)?
    public var onOpenControlCenter: (() -> Void)?

    /// Thread-safe RAII token removing the `NSWindow.didMoveNotification` observer on deinit.
    private final class MoveObserverToken: @unchecked Sendable {
        private let token: NSObjectProtocol
        init(_ token: NSObjectProtocol) { self.token = token }
        deinit { NotificationCenter.default.removeObserver(token) }
    }

    public init() {
        var copyHandler: (String) -> Void = { _ in }
        var insertHandler: (String) -> Void = { _ in }
        var pinHandler: () -> Void = {}
        var stopHandler: () -> Void = {}
        var dismissHandler: () -> Void = {}
        var ccHandler: () -> Void = {}

        let model = self.model
        // Defer closures via weak-self box initialized immediately below
        let box = CallbackBox()
        copyHandler = { box.onCopy($0) }
        insertHandler = { box.onInsert($0) }
        pinHandler = { box.onTogglePin() }
        stopHandler = { box.onStop() }
        dismissHandler = { box.onDismiss() }
        ccHandler = { box.onControlCenter() }

        let view = OutputPanelView(
            model: model,
            onCopy: copyHandler,
            onInsert: insertHandler,
            onTogglePin: pinHandler,
            onStop: stopHandler,
            onDismiss: dismissHandler,
            onOpenControlCenter: ccHandler
        )
        host = InteractiveHostingView(rootView: view)
        panel = NonActivatingInteractivePanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.contentView = host
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = false // Interactive without taking focus!
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        cachedLineHeight = ceil(NSFont.systemFont(ofSize: 14).ascender - NSFont.systemFont(ofSize: 14).descender + NSFont.systemFont(ofSize: 14).leading)

        box.onCopy = { [weak self] text in
            self?.copyText(text)
        }
        box.onInsert = { [weak self] text in
            self?.onInsertRequested?(text)
            self?.model.insertedFlash = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self?.model.insertedFlash = false }
        }
        box.onTogglePin = { [weak self] in self?.togglePin() }
        box.onStop = { [weak self] in self?.onStopRequested?() }
        box.onDismiss = { [weak self] in self?.hide() }
        box.onControlCenter = { [weak self] in self?.onOpenControlCenter?() }

        let token = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleUserDragMoved()
            }
        }
        self.moveToken = MoveObserverToken(token)
    }

    private final class CallbackBox {
        var onCopy: (String) -> Void = { _ in }
        var onInsert: (String) -> Void = { _ in }
        var onTogglePin: () -> Void = {}
        var onStop: () -> Void = {}
        var onDismiss: () -> Void = {}
        var onControlCenter: () -> Void = {}
    }

    public var isVisible: Bool { panel.isVisible }
    public var isPinned: Bool { model.isPinned }
    public var isCopiedConfirmationVisible: Bool { model.copiedFlash }
    public var currentFrame: CGRect { panel.frame }

    /// Copies `text` to `pasteboard` and triggers the visual `"Copied to Clipboard"` confirmation state.
    public func copyText(_ text: String, pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        model.copiedFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.model.copiedFlash = false
        }
    }

    /// Toggles stationary pinning at the panel's current position, or unpins back to the configured anchor.
    public func togglePin() {
        let s = settingsProvider()
        let next = !model.isPinned
        model.isPinned = next
        s.panelPinned = next
        if next {
            s.panelPinnedOrigin = panel.frame.origin
            hideWork?.cancel()
            hideWork = nil
        } else {
            s.panelPinnedOrigin = nil
            relayoutAndPlace()
        }
    }

    private func handleUserDragMoved() {
        guard !isProgrammaticMove, panel.isVisible else { return }
        let s = settingsProvider()
        guard s.panelAnchor != .cursorFollow else { return }
        model.isPinned = true
        s.panelPinned = true
        s.panelPinnedOrigin = panel.frame.origin
        hideWork?.cancel()
        hideWork = nil
    }

    public var frameDescription: String {
        let f = panel.frame
        let m = NSEvent.mouseLocation
        return "(\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height))) visible=\(panel.isVisible) mouse=(\(Int(m.x)),\(Int(m.y)))"
    }

    public func applyAppearance() {
        let s = settingsProvider()
        model.themeChoice = s.theme
        model.customAccentHex = s.customAccentHex
        model.fontSize = s.panelFontSize
        model.opacity = s.panelOpacity
        model.wakeWordActive = s.wakeWordEnabled
        model.isPinned = s.panelPinned
        let font = NSFont.systemFont(ofSize: s.panelFontSize)
        cachedLineHeight = max(14, ceil(font.ascender - font.descender + font.leading))
        if panel.isVisible {
            relayoutAndPlace()
        }
    }

    public func show(_ phase: BubblePhase, hideAfter: TimeInterval? = nil) {
        hideWork?.cancel()
        hideWork = nil
        let s = settingsProvider()
        if model.themeChoice != s.theme { model.themeChoice = s.theme }
        if model.customAccentHex != s.customAccentHex { model.customAccentHex = s.customAccentHex }
        if model.fontSize != s.panelFontSize { model.fontSize = s.panelFontSize }
        if model.opacity != s.panelOpacity { model.opacity = s.panelOpacity }
        if model.isPinned != s.panelPinned { model.isPinned = s.panelPinned }

        let phaseKindChanged = isDifferentKind(model.phase, phase)
        if model.phase != phase { model.phase = phase }
        if case .listening = phase { } else { model.level = 0 }
        updateLevelTimer()

        if !panel.isVisible || phaseKindChanged {
            pendingLayoutWork?.cancel()
            pendingLayoutWork = nil
            relayoutAndPlace()
            if !panel.isVisible {
                panel.orderFrontRegardless()
                updateCursorFollowing(anchor: s.panelAnchor)
            }
        } else {
            // Debounce per-token streaming relayouts to ~30 Hz (eliminates layout thrashing)
            if pendingLayoutWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    self?.pendingLayoutWork = nil
                    self?.relayoutAndPlace()
                }
                pendingLayoutWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.033, execute: work)
            }
        }

        if let hideAfter, hideAfter > 0, !model.isPinned {
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter, execute: work)
        }
    }

    public func hide() {
        hideWork?.cancel()
        hideWork = nil
        pendingLayoutWork?.cancel()
        pendingLayoutWork = nil
        stopFollowing()
        levelTimer?.invalidate()
        levelTimer = nil
        panel.orderOut(nil)
    }

    private func isDifferentKind(_ a: BubblePhase, _ b: BubblePhase) -> Bool {
        switch (a, b) {
        case (.answer, .answer): return false
        default: return a != b
        }
    }

    private func relayoutAndPlace() {
        let screen = targetScreen()
        let lines = BubblePlacement.maxAnswerLines(visibleHeight: screen?.visibleFrame.height ?? 800, lineHeight: cachedLineHeight)
        if model.maxAnswerLines != lines { model.maxAnswerLines = lines }
        host.layoutSubtreeIfNeeded()
        place(size: host.fittingSize)
    }

    private func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }

    private func updateCursorFollowing(anchor: OutputPanelAnchor) {
        if anchor == .cursorFollow {
            panel.ignoresMouseEvents = true
            startFollowing()
        } else {
            panel.ignoresMouseEvents = false
            stopFollowing()
        }
    }

    private func startFollowing() {
        stopFollowing()
        let kinds: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: kinds, handler: { [weak self] _ in
            Task { @MainActor [weak self] in self?.place() }
        }) { mouseMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: kinds, handler: { [weak self] e in
            Task { @MainActor [weak self] in self?.place() }
            return e
        }) { mouseMonitors.append(l) }
    }

    private func stopFollowing() {
        mouseMonitors.forEach(NSEvent.removeMonitor)
        mouseMonitors.removeAll()
    }

    private func updateLevelTimer() {
        if case .listening = model.phase {
            guard levelTimer == nil else { return }
            let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.model.level = self.levelProvider()
                }
            }
            RunLoop.main.add(t, forMode: .common)
            levelTimer = t
        } else {
            levelTimer?.invalidate()
            levelTimer = nil
        }
    }

    private func place(size: CGSize? = nil) {
        let size = size ?? panel.frame.size
        guard let visible = targetScreen()?.visibleFrame else { return }
        let s = settingsProvider()
        let pinnedOrigin = s.panelPinned ? s.panelPinnedOrigin : nil
        let placed = OutputPanelPlacement.origin(
            for: s.panelAnchor,
            panelSize: size,
            visibleFrame: visible,
            pinnedOrigin: pinnedOrigin,
            mouse: NSEvent.mouseLocation,
            previousCursorSide: side
        )
        side = placed.side
        let target = NSRect(origin: placed.origin, size: size).integral
        guard target != panel.frame else { return }
        let resized = target.size != panel.frame.size
        isProgrammaticMove = true
        panel.setFrame(target, display: resized)
        isProgrammaticMove = false
        if resized { panel.invalidateShadow() }
    }
}

/// Visual on-screen target ring overlay implementing the `point_at` / `POINT` feature (previously missing).
@MainActor
public final class PointerHighlightController {
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    public init() {}

    /// Shows an animated golden highlight ring at a global top-left screen point for `duration` seconds.
    public func show(atTopLeftPoint p: CGPoint, label: String, duration: TimeInterval = 4.0) {
        hide()
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return }
        let appKitPoint = NSPoint(x: p.x, y: primaryHeight - p.y)
        let ringSize = CGSize(width: 220, height: 90)
        let view = VStack(spacing: 4) {
            Circle()
                .stroke(Color(red: 0.98, green: 0.79, blue: 0.20), lineWidth: 4)
                .background(Circle().fill(Color(red: 0.98, green: 0.79, blue: 0.20).opacity(0.22)))
                .frame(width: 44, height: 44)
                .shadow(color: .black.opacity(0.45), radius: 6)
            if !label.isEmpty {
                Text(ControlText.clip(label, limit: 40))
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color(red: 0.98, green: 0.79, blue: 0.20))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(.black))
            }
        }
        .frame(width: ringSize.width, height: ringSize.height)

        let host = NSHostingView(rootView: view)
        let origin = NSPoint(x: appKitPoint.x - ringSize.width / 2, y: appKitPoint.y - ringSize.height + 24)
        let p = NSPanel(contentRect: NSRect(origin: origin, size: ringSize),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.contentView = host
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .screenSaver
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.orderFrontRegardless()
        self.panel = p

        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    public func hide() {
        hideWork?.cancel()
        hideWork = nil
        panel?.orderOut(nil)
        panel = nil
    }
}
