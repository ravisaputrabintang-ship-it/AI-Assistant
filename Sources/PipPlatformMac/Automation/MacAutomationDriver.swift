import AppKit
import Foundation
import PipCore
import PipServices

/// Universal macOS desktop automation driver executing all `ToolRegistry` OS, UI, and input tools
/// across ANY application (native AppKit/SwiftUI, Chromium/Electron browsers like Canva/Figma,
/// video editors like CapCut/DaVinci Resolve, messaging apps like WhatsApp/Discord, IDEs, and spreadsheets).
@MainActor
public final class MacAutomationDriver {
    public let controller: MacController
    public let textInjector: TextInjector
    public let permissions: any PermissionChecking
    public let workspace: any WorkspaceProviding
    private let bundleID: String
    private let screenCaptureOverride: (@MainActor () async throws -> Screenshot)?
    private let debugDirProvider: () -> URL?
    private let onPointerHighlight: ((CGPoint, String) -> Void)?

    /// Most recent semantic UI snapshot (allows `ui_click(element_id:)` without re-walking the AX tree).
    public private(set) var lastSnapshot: UISnapshot?
    /// Most recent screenshot (used to map normalized `[y,x]` coordinates to global display points).
    public private(set) var lastScreenshot: Screenshot?

    public init(controller: MacController,
                bundleID: String = Bundle.main.bundleIdentifier ?? "local.pip.Pip",
                permissions: any PermissionChecking = MacPermissionChecker(),
                workspace: (any WorkspaceProviding)? = nil,
                fallbackPasteboard: NSPasteboard = .general,
                screenCaptureOverride: (@MainActor () async throws -> Screenshot)? = nil,
                debugDirProvider: @escaping () -> URL? = { nil },
                onPointerHighlight: ((CGPoint, String) -> Void)? = nil) {
        let resolvedWorkspace = workspace ?? MacWorkspaceProvider(accessibility: controller.accessibility)
        self.controller = controller
        self.permissions = permissions
        self.workspace = resolvedWorkspace
        self.textInjector = TextInjector(
            controller: controller,
            permissions: permissions,
            workspace: resolvedWorkspace,
            pasteboard: fallbackPasteboard
        )
        self.bundleID = bundleID
        self.screenCaptureOverride = screenCaptureOverride
        self.debugDirProvider = debugDirProvider
        self.onPointerHighlight = onPointerHighlight
    }

    /// Captures rich `ActiveWindowContext` (frontmost app, web-app category, window title, focused field, selection)
    /// off `@MainActor`.
    public func currentWindowContext(fallbackApp: NSRunningApplication? = nil) async -> ActiveWindowContext? {
        let fb = fallbackApp.map { RunningAppInfo(runningApp: $0) }
        return await workspace.activeWindowContext(excludingPID: getpid(), fallbackApp: fb)
    }

    /// Lightweight active desktop metadata wrapper (kept for source compatibility).
    public func currentAppContext() async -> (name: String?, bundleID: String?, windowTitle: String?) {
        guard let ctx = await currentWindowContext() else { return (nil, nil, nil) }
        return (ctx.appName, ctx.bundleID, ctx.windowTitle)
    }

    /// Preloads a semantic `UISnapshot` for the active window (used on Turn 1 for 1-pass UI execution).
    public func preloadUISnapshot(preferredTargetApp: NSRunningApplication? = nil) async -> UISnapshot? {
        guard permissions.accessibilityGranted(),
              let app = resolvedFrontApp(fallback: preferredTargetApp) else {
            return nil
        }
        let snap = await workspace.inspectUI(app: app)
        lastSnapshot = snap
        return snap
    }

    /// Evaluates policy facts (focus security / clicked AX label) off-main-thread before running a tool.
    public func preflightFacts(for call: ToolCall) async -> (focus: FocusSecurity, clickedLabel: String?) {
        guard let tool = ToolName(rawValue: call.name) else { return (.notSecure, nil) }
        var focus = FocusSecurity.notSecure
        var label: String?
        if tool == .injectText || tool == .uiType || tool == .uiKeys {
            focus = await workspace.focusSecurity()
        } else if tool == .uiClick || tool == .uiDoubleClick || tool == .uiRightClick {
            if let elemID = call.intArg("element_id"), let node = lastSnapshot?.element(withID: elemID) {
                label = node.title
            } else if let pt = resolveTargetPoint(for: call) {
                label = await workspace.label(at: pt)
            }
        }
        return (focus, label)
    }

    /// Executes a policy-approved desktop/UI tool and returns a structured `ToolExecutionResult` + optional fresh screenshot.
    public func execute(_ call: ToolCall,
                        preferredTargetApp: NSRunningApplication? = nil,
                        releasingEsc: (@MainActor (@MainActor () -> Void) async -> Void)? = nil) async -> (result: ToolExecutionResult, screenshot: Screenshot?) {
        guard let tool = ToolName(rawValue: call.name) else {
            return (fail(call, "Unknown tool."), nil)
        }

        switch tool {
        case .openApp:
            guard let name = call.stringArg("app_name"), !name.isEmpty else {
                return (fail(call, "Missing app_name."), nil)
            }
            let launched = await workspace.openOrActivateApp(named: name)
            let ok = launched != nil
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: ok,
                                        summary: ok ? "Opened \(launched?.name ?? name)." : "Could not find or open \(name)."), nil)

        case .openURL:
            guard let raw = call.stringArg("url"), let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
                return (fail(call, "Invalid URL."), nil)
            }
            let ok = workspace.openURL(url)
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: ok,
                                        summary: ok ? "Opened \(url.absoluteString)." : "Could not open URL."), nil)

        case .focusWindow:
            guard let name = call.stringArg("app_name"), !name.isEmpty else {
                return (fail(call, "Missing app_name."), nil)
            }
            let winSub = call.stringArg("window_title")
            let ok = await workspace.focusWindow(appName: name, windowTitleSubstring: winSub)
            let desc = (winSub?.isEmpty == false) ? "\(name) window matching \"\(winSub!)\"" : name
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: ok,
                                        summary: ok ? "Focused \(desc)." : "Could not find \(desc)."), nil)

        case .systemControl:
            guard let cmd = call.stringArg("command") else { return (fail(call, "Missing command."), nil) }
            let ok = await runSystemControl(command: cmd, level: call.intArg("level"))
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: ok,
                                        summary: ok ? "Executed \(cmd)." : "System command \(cmd) failed."), nil)

        case .injectText:
            guard let text = call.stringArg("text"), !text.isEmpty else {
                return (fail(call, "Missing text."), nil)
            }
            let fmt = call.stringArg("format")
            let preferTabular = fmt == "tabular" || text.contains("\t")
            let preferKeystrokes = fmt == "keystrokes"
            let res = await textInjector.inject(
                text,
                into: preferredTargetApp,
                preferTabularPaste: preferTabular,
                preferKeystrokes: preferKeystrokes
            )
            switch res {
            case .insertedViaAX, .insertedViaClipboardPaste, .insertedViaTyping:
                return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                            summary: "Inserted text (\(text.count) chars) into the active window."), nil)
            case .copiedToClipboardFallback(let reason):
                return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                            summary: reason, missingPermission: .accessibility, usedFallback: true), nil)
            case .blocked(let reason), .failed(let reason):
                return (fail(call, reason), nil)
            }

        case .readSelectedText:
            guard permissions.accessibilityGranted() else {
                return (missingPerm(call, .accessibility, "Accessibility permission is off — cannot read selected text. Enable Accessibility in Control Center → Permissions."), nil)
            }
            if let sel = await workspace.readSelectedText() {
                return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true, summary: sel), nil)
            }
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: false,
                                        summary: "No selected text readable via Accessibility."), nil)

        case .inspectActiveUI:
            if !permissions.accessibilityGranted() {
                // Graceful fallback: capture a visual screenshot so the model can still inspect & guide or point
                if permissions.screenRecordingGranted(), let shot = try? await captureActiveDisplay() {
                    lastScreenshot = shot
                    return (ToolExecutionResult(
                        callID: call.id,
                        toolName: call.name,
                        succeeded: true,
                        summary: "Accessibility permission is off; fell back to visual screenshot (\(shot.pixelWidth)x\(shot.pixelHeight)). Use normalized [y,x] coordinates to identify controls, or enable Accessibility in Control Center → Permissions to click/type.",
                        missingPermission: .accessibility,
                        usedFallback: true
                    ), shot)
                }
                return (missingPerm(call, .accessibility, "Accessibility permission is off and Screen Recording is unavailable. Enable them in Control Center → Permissions."), nil)
            }
            guard let app = resolvedFrontApp(fallback: preferredTargetApp) else {
                return (fail(call, "No active application window found."), nil)
            }
            let snap = await workspace.inspectUI(app: app)
            lastSnapshot = snap
            // Canvas/WebGL fallback (Canva, Figma, Blender, video timelines) when AX tree exposes 0 interactive controls
            if snap.elements.isEmpty, permissions.screenRecordingGranted(), let shot = try? await captureActiveDisplay() {
                lastScreenshot = shot
                return (ToolExecutionResult(
                    callID: call.id,
                    toolName: call.name,
                    succeeded: true,
                    summary: snap.promptSummary() + "\nCaptured visual screenshot (\(shot.pixelWidth)x\(shot.pixelHeight)) as canvas fallback; use normalized [y,x] coordinates.",
                    usedFallback: true
                ), shot)
            }
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                        summary: snap.promptSummary()), nil)

        case .captureScreen:
            guard permissions.screenRecordingGranted() else {
                return (missingPerm(call, .screenRecording, "Screen Recording permission is off. Enable it in Control Center → Permissions."), nil)
            }
            do {
                let shot = try await captureActiveDisplay()
                lastScreenshot = shot
                return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                            summary: "Captured display \(shot.pixelWidth)x\(shot.pixelHeight)."), shot)
            } catch {
                return (fail(call, "Screen capture failed: \(error)"), nil)
            }

        case .uiMoveMouse:
            guard permissions.accessibilityGranted() else {
                return (missingPerm(call, .accessibility, "Accessibility permission is required to move the mouse. Enable it in Control Center → Permissions."), nil)
            }
            guard let pt = resolveTargetPoint(for: call) else {
                return (fail(call, "Could not resolve hover target coordinates. Call inspect_active_ui or capture_screen first."), nil)
            }
            controller.moveMouse(to: pt)
            let target = call.stringArg("target") ?? "target"
            PipLog.info("driver ui_move_mouse at=(\(Int(pt.x)),\(Int(pt.y))) targetLen=\(target.count)")
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                        summary: "Moved cursor to \(target)."), nil)

        case .uiClick, .uiDoubleClick, .uiRightClick:
            guard permissions.accessibilityGranted() else {
                return (missingPerm(call, .accessibility, "Accessibility permission is required to click. Enable it in Control Center → Permissions."), nil)
            }
            guard let pt = resolveTargetPoint(for: call) else {
                return (fail(call, "Could not resolve click target coordinates. Call inspect_active_ui or capture_screen first."), nil)
            }
            let modifiers = call.modifiersArg("modifiers")
            if tool == .uiClick {
                let count = min(max(call.intArg("click_count") ?? 1, 1), 3)
                await controller.click(at: pt, button: .left, clickCount: count, modifiers: modifiers)
            } else if tool == .uiDoubleClick {
                await controller.doubleClick(at: pt, modifiers: modifiers)
            } else {
                controller.rightClick(at: pt, modifiers: modifiers)
            }
            let target = call.stringArg("target") ?? "target"
            PipLog.info("driver \(tool.rawValue) at=(\(Int(pt.x)),\(Int(pt.y))) mods=\(modifiers.count) targetLen=\(target.count)")
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                        summary: "Performed \(tool.rawValue) on \(target)."), nil)

        case .uiDrag:
            guard permissions.accessibilityGranted() else {
                return (missingPerm(call, .accessibility, "Accessibility permission is required to drag. Enable it in Control Center → Permissions."), nil)
            }
            guard let fy = call.doubleArg("from_y"), let fx = call.doubleArg("from_x"),
                  let ty = call.doubleArg("to_y"), let tx = call.doubleArg("to_x"),
                  let bounds = currentDisplayBounds() else {
                return (fail(call, "Missing drag coordinates or display bounds."), nil)
            }
            let p1 = ControlPoint.screenPoint((fy, fx), order: .yx, displayBounds: bounds)
            let p2 = ControlPoint.screenPoint((ty, tx), order: .yx, displayBounds: bounds)
            let modifiers = call.modifiersArg("modifiers")
            await controller.drag(from: p1, to: p2, modifiers: modifiers)
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true, summary: "Dragged to target."), nil)

        case .uiType:
            guard permissions.accessibilityGranted() else {
                return (missingPerm(call, .accessibility, "Accessibility permission is required to type. Enable it in Control Center → Permissions."), nil)
            }
            guard let text = call.stringArg("text"), !text.isEmpty else { return (fail(call, "Missing text."), nil) }
            await controller.type(text)
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                        summary: "Typed \(text.count) characters."), nil)

        case .uiKeys:
            guard permissions.accessibilityGranted() else {
                return (missingPerm(call, .accessibility, "Accessibility permission is required to press shortcuts. Enable it in Control Center → Permissions."), nil)
            }
            let stepsArr = call.stringArrayArg("steps")
            let combos: [KeyCombo]
            if !stepsArr.isEmpty {
                var parsed: [KeyCombo] = []
                for step in stepsArr {
                    guard let seq = KeyCombo.parseSequence(step) else {
                        return (fail(call, "Invalid key combo in steps: \(step)"), nil)
                    }
                    parsed.append(contentsOf: seq)
                }
                combos = parsed
            } else if let raw = call.stringArg("keys"), let seq = KeyCombo.parseSequence(raw) {
                combos = seq
            } else {
                return (fail(call, "Invalid key combo."), nil)
            }

            let ctrl = self.controller
            for (idx, combo) in combos.enumerated() {
                if Task.isCancelled { break }
                let isPlainEsc = (combo.key == "escape" && combo.modifiers.isEmpty)
                if isPlainEsc, let releasingEsc {
                    await releasingEsc { ctrl.press(combo) }
                } else {
                    ctrl.press(combo)
                }
                if idx + 1 < combos.count {
                    try? await Task.sleep(for: .milliseconds(35))
                }
            }
            let joined = combos.map(\.description).joined(separator: ", ")
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                        summary: "Pressed \(joined)."), nil)

        case .uiScroll:
            guard permissions.accessibilityGranted() else {
                return (missingPerm(call, .accessibility, "Accessibility permission is required to scroll. Enable it in Control Center → Permissions."), nil)
            }
            guard let dirStr = call.stringArg("direction"), let dir = ScrollDirection(rawValue: dirStr) else {
                return (fail(call, "Invalid scroll direction."), nil)
            }
            let isPixel = call.stringArg("unit")?.lowercased() == "pixel"
            let maxAmt = isPixel ? 100 : 10
            let defaultAmt = isPixel ? 30 : 4
            let amt = min(max(call.intArg("amount") ?? defaultAmt, 1), maxAmt)
            let targetPt = resolveTargetPoint(for: call)
            controller.scroll(dir, amt, at: targetPt, isPixel: isPixel)
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                        summary: "Scrolled \(dir.rawValue) by \(amt)\(isPixel ? "px" : " lines")."), nil)

        case .pointAt:
            guard let y = call.doubleArg("y"), let x = call.doubleArg("x"),
                  let bounds = currentDisplayBounds() else {
                return (fail(call, "Missing point coordinates."), nil)
            }
            let pt = ControlPoint.screenPoint((y, x), order: .yx, displayBounds: bounds)
            let label = call.stringArg("label") ?? ""
            onPointerHighlight?(pt, label)
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                        summary: "Highlighted \(label.isEmpty ? "point" : label) on screen."), nil)

        case .wait:
            let ms = min(max(call.intArg("ms") ?? 500, 100), 3000)
            try? await Task.sleep(for: .milliseconds(ms))
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                        summary: "Waited \(ms)ms."), nil)

        case .requestConfirmation:
            let action = call.stringArg("proposed_action") ?? call.stringArg("reason") ?? "action"
            return (ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: true,
                                        summary: "User approved: \(action). Proceed with executing it."), nil)

        case .getWeather, .getCurrentLocation, .openSettings:
            return (fail(call, "Handled by Pip coordinator."), nil)
        }
    }

    // MARK: Helpers

    public func setLastScreenshot(_ shot: Screenshot?) {
        self.lastScreenshot = shot
    }

    public func setLastSnapshot(_ snap: UISnapshot?) {
        self.lastSnapshot = snap
    }

    private func captureActiveDisplay() async throws -> Screenshot {
        if let override = screenCaptureOverride {
            return try await override()
        }
        return try await ScreenCapturer.captureDisplayUnderCursor(excludingBundleID: bundleID, debugDir: debugDirProvider())
    }

    private func fail(_ call: ToolCall, _ message: String) -> ToolExecutionResult {
        ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: false, summary: message)
    }

    private func missingPerm(_ call: ToolCall, _ kind: MissingPermissionKind, _ message: String) -> ToolExecutionResult {
        ToolExecutionResult(callID: call.id, toolName: call.name, succeeded: false, summary: message, missingPermission: kind)
    }

    private func resolvedFrontApp(fallback: NSRunningApplication?) -> RunningAppInfo? {
        if let front = workspace.frontmostApp(excludingPID: getpid()) {
            return front
        }
        if let fallback, !fallback.isTerminated {
            return RunningAppInfo(runningApp: fallback)
        }
        return nil
    }

    private func currentDisplayBounds() -> CGRect? {
        if let shot = lastScreenshot { return shot.displayBounds }
        return CGDisplayBounds(CGMainDisplayID())
    }

    private func resolveTargetPoint(for call: ToolCall) -> CGPoint? {
        if let elemID = call.intArg("element_id"), let node = lastSnapshot?.element(withID: elemID) {
            return node.center
        }
        if let y = call.doubleArg("y"), let x = call.doubleArg("x"), let bounds = currentDisplayBounds() {
            return ControlPoint.screenPoint((y, x), order: .yx, displayBounds: bounds)
        }
        return nil
    }

    private func runSystemControl(command: String, level: Int?) async -> Bool {
        let script: String
        switch command {
        case "volume_up":
            script = "set volume output volume ((output volume of (get volume settings)) + 10)"
        case "volume_down":
            script = "set volume output volume ((output volume of (get volume settings)) - 10)"
        case "mute_toggle":
            script = "set volume output muted (not (output muted of (get volume settings)))"
        case "volume_set":
            let pct = min(max(level ?? 50, 0), 100)
            script = "set volume output volume \(pct)"
        case "media_play_pause":
            controller.postMediaKey(16) // NX_KEYTYPE_PLAY
            return true
        case "media_next":
            controller.postMediaKey(17) // NX_KEYTYPE_NEXT
            return true
        case "media_previous":
            controller.postMediaKey(18) // NX_KEYTYPE_PREVIOUS
            return true
        case "brightness_up":
            controller.postMediaKey(2)  // NX_KEYTYPE_BRIGHTNESS_UP
            return true
        case "brightness_down":
            controller.postMediaKey(3)  // NX_KEYTYPE_BRIGHTNESS_DOWN
            return true
        default:
            return false
        }
        return await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            do {
                try proc.run()
                proc.waitUntilExit()
                return proc.terminationStatus == 0
            } catch {
                return false
            }
        }.value
    }
}
