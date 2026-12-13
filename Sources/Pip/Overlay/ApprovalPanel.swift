import AppKit
import PipCore
import SwiftUI

/// The chat box look: warm yellow body, thick black outline, black capsule buttons with yellow text,
/// a small gold crown on the top-left corner. Flat SwiftUI colours, no image.
enum ApprovalStyle {
    static let yellow = Color(red: 0.98, green: 0.79, blue: 0.20)
    static let gold = Color(red: 0.96, green: 0.72, blue: 0.10)
    static let width: CGFloat = 380
    static let maxLineLength = 120
}

struct ApprovalView: View {
    let title: String
    let lines: [String]
    let note: String
    /// Numbered like a plan (1. 2. …) when true; plain lines (a check's reason, "Next: …") when false.
    var numbered = true
    let onDo: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(ControlText.clip(title, limit: 2 * ApprovalStyle.maxLineLength))
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(.black)
                .lineLimit(2)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                    Text(numbered ? "\(i + 1). \(ControlText.clip(line))" : ControlText.clip(line))
                        .font(.system(size: 14)).foregroundStyle(.black)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !note.isEmpty {
                Text(ControlText.clip(note)).font(.system(size: 12)).foregroundStyle(.black.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                capsule("Do it", action: onDo)
                capsule("Cancel", action: onCancel)
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(width: ApprovalStyle.width, alignment: .leading)
        .background(ApprovalStyle.yellow, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.black, lineWidth: 4))
        .overlay(alignment: .topLeading) {
            Image(systemName: "crown.fill")
                .font(.system(size: 26))
                .foregroundStyle(ApprovalStyle.gold)
                .rotationEffect(.degrees(-15))
                .offset(x: -8, y: -20)
        }
        // Room for the crown above and left of the box.
        .padding(.top, 22)
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.bottom, 6)
    }

    private func capsule(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(ApprovalStyle.yellow)
                .padding(.horizontal, 18).padding(.vertical, 7)
                .background(Capsule().fill(.black))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// A hosting view that acts on the first click, so a button in the non-activating panel works at once.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Never takes key focus from the user's app. If Esc does reach it, that counts as "No".
private final class ApprovalNSPanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { false }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?() } else { super.keyDown(with: event) }
    }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

/// Shows the plan (or a pause's reason) with **Do it** / **Cancel**. No default button: Return does nothing.
@MainActor
final class ApprovalPanelController {
    private var panel: ApprovalNSPanel?
    private var completion: ((Bool) -> Void)?
    private var timeoutWork: DispatchWorkItem?
    /// Esc anywhere while the panel is up counts as Cancel. The panel never becomes key, so its own
    /// keyDown never sees Esc; a global monitor does (it needs Accessibility; without it Esc is simply
    /// not seen and Cancel, the timeout or the hotkey still close the panel).
    private var escMonitors: [Any] = []

    var isShowing: Bool { panel != nil }

    /// `completion(true)` only from **Do it**; Cancel, Esc, the timeout or `close()` give `false`. Called exactly once.
    /// `numbered` is for a plan; an ask passes its reason and "Next: …" lines with `numbered: false`.
    func show(title: String, lines: [String], note: String, timeout: TimeInterval = 60,
              numbered: Bool = true, completion: @escaping (Bool) -> Void) {
        if isShowing { finish(false) }
        self.completion = completion
        let view = ApprovalView(title: title, lines: lines, note: note, numbered: numbered,
                                onDo: { [weak self] in self?.finish(true) },
                                onCancel: { [weak self] in self?.finish(false) })
        let host = FirstMouseHostingView(rootView: view)
        let panel = ApprovalNSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.onEscape = { [weak self] in self?.finish(false) }
        panel.contentView = host
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        panel.setContentSize(size)
        panel.setFrameOrigin(Self.origin(for: size))
        self.panel = panel
        panel.orderFrontRegardless()
        watchEscape()

        let work = DispatchWorkItem { [weak self] in self?.finish(false) }
        timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    /// Closes the panel; counts as "No" if it was still waiting.
    func close() { finish(false) }

    private func watchEscape() {
        let handle: (NSEvent) -> Void = { [weak self] event in
            if event.keyCode == 53 { self?.finish(false) }
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { event in
            MainActor.assumeIsolated { handle(event) }
        }) { escMonitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            MainActor.assumeIsolated { handle(event) }
            return event
        }) { escMonitors.append(m) }
    }

    private func finish(_ answer: Bool) {
        timeoutWork?.cancel()
        timeoutWork = nil
        for m in escMonitors { NSEvent.removeMonitor(m) }
        escMonitors = []
        panel?.orderOut(nil)
        panel = nil
        guard let done = completion else { return }
        completion = nil
        done(answer)
    }

    /// Just below-right of the cursor, on the cursor's screen, kept inside its visible frame.
    private static func origin(for size: CGSize) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var x = mouse.x + 16
        var y = mouse.y - 16 - size.height
        x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
        y = min(max(y, visible.minY + 8), visible.maxY - size.height - 8)
        return NSPoint(x: x, y: y)
    }

    /// Development aid for `--panel-demo`: the panel view as a PNG at scale 2.
    static func renderPNG(title: String, lines: [String], note: String, to path: String) -> Bool {
        let view = ApprovalView(title: title, lines: lines, note: note, onDo: {}, onCancel: {})
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let cg = renderer.cgImage else { return false }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: path))) != nil
    }
}
