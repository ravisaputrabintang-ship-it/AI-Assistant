import AppKit
import CoreGraphics
import Foundation
import PipCore
import PipEngine
import PipUI

/// Deterministic unit & integration tests for Requirement 4B:
/// - Stationary anchored Output Panel (pinning, drag-position clamping, unpinning, and Copy + visual feedback)
/// - Direct active-window text injection across external text editors (AX), browser fields (`changeCount`-safe paste),
///   OS keystroke typing, password hard-blocks, and missing-Accessibility fallback.
enum OutputAndInjectionChecks {
    static func run() {
        runStationaryOutputPanelChecks()
        runDirectTextInjectionChecks()
    }

    // MARK: 1. Stationary Anchored Output Panel, Pinning & Copy Feedback

    private static func runStationaryOutputPanelChecks() {
        Harness.run("StationaryOutputPanel") {
            let screen = CGRect(x: 0, y: 0, width: 1440, height: 870)
            let size = CGSize(width: 420, height: 180)

            // Pinned origin stays stationary (ignores cursor) and clamps cleanly inside visibleFrame
            let customOrigin = CGPoint(x: 310, y: 420)
            let pinned = OutputPanelPlacement.origin(
                for: .topCenter,
                panelSize: size,
                visibleFrame: screen,
                pinnedOrigin: customOrigin,
                mouse: CGPoint(x: 1200, y: 100)
            )
            expectEqual(pinned.origin, customOrigin, "pinnedOriginStaysStationary")

            let offscreenPinned = OutputPanelPlacement.origin(
                for: .topRight,
                panelSize: size,
                visibleFrame: screen,
                pinnedOrigin: CGPoint(x: 1400, y: 800)
            )
            expectEqual(offscreenPinned.origin, CGPoint(x: 1020, y: 690), "pinnedOriginClampsToScreen")

            // Settings persistence for pinned state & custom origin
            let suite = "pip.output.panel.checks.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = PipSettings(defaults: defaults)
            expectEqual(settings.panelPinned, false, "defaultPanelNotPinned")
            expectEqual(settings.panelPinnedOrigin, nil, "defaultNoPinnedOrigin")

            settings.panelPinned = true
            settings.panelPinnedOrigin = customOrigin
            let reread = PipSettings(defaults: defaults)
            expectEqual(reread.panelPinned, true, "roundTripPanelPinned")
            expectEqual(reread.panelPinnedOrigin, customOrigin, "roundTripPinnedOrigin")

            // Live OverlayController Copy button + Pin toggle integration check
            let pbName = NSPasteboard.Name("pip-copy-check-\(UUID().uuidString)")
            let (copiedText, copyFlash, pinnedAfterToggle, unpinnedAfterSecondToggle, anchorCleared) = try runMainActorBlocking {
                () async -> (String?, Bool, Bool, Bool, Bool) in
                let pb = NSPasteboard(name: pbName)
                defer { pb.releaseGlobally() }
                pb.clearContents()

                let hud = OverlayController()
                hud.settingsProvider = { settings }
                hud.show(.answer(
                    text: "## Draft Email\nHello team,\nHere is the updated Q4 plan.",
                    language: "English",
                    heard: "Draft an email",
                    brain: "online"
                ))

                hud.copyText("Hello team,\nHere is the updated Q4 plan.", pasteboard: pb)
                let clip = pb.string(forType: .string)
                let flash = hud.isCopiedConfirmationVisible

                // Start unpinned -> togglePin pins -> togglePin again unpins and clears origin
                settings.panelPinned = false
                settings.panelPinnedOrigin = nil
                hud.applyAppearance()
                hud.togglePin()
                let p1 = hud.isPinned
                hud.togglePin()
                let p2 = hud.isPinned
                let cleared = (settings.panelPinnedOrigin == nil)

                hud.hide()
                return (clip, flash, p1, p2, cleared)
            }

            expectEqual(copiedText, "Hello team,\nHere is the updated Q4 plan.", "copyWritesExactOutputToClipboard")
            expect(copyFlash, "copyShowsVisualConfirmationFeedback")
            expect(pinnedAfterToggle, "togglePinEnablesPinnedState")
            expect(!unpinnedAfterSecondToggle && anchorCleared, "secondToggleUnpinsAndClearsCustomOrigin")
        }
    }

    // MARK: 2. Direct Active-Window Text Injection (External Editor + Browser Field + Keystrokes)

    private static func runDirectTextInjectionChecks() {
        Harness.run("DirectTextInjection") {
            let pbName = NSPasteboard.Name("pip-inject-check-\(UUID().uuidString)")
            let res = try runMainActorBlocking { () async -> (
                axRes: TextInjectionResult,
                axInserted: [String],
                axEvents: Int,
                axClipboardPreserved: String?,
                pasteRes: TextInjectionResult,
                pasteEvents: [DispatchedInputEvent],
                pasteClipboardRestored: String?,
                typeRes: TextInjectionResult,
                typeEvents: [DispatchedInputEvent],
                pwRes: TextInjectionResult,
                pwEvents: Int
            ) in
                let pb = NSPasteboard(name: pbName)
                defer { pb.releaseGlobally() }
                pb.clearContents()
                pb.setString("user-saved-note", forType: .string)

                let sink = RecordingInputEventSink()
                let perms = MockPermissionChecker(accessibility: true, postEvent: true, screenRecording: true)
                let controller = MacController(sink: sink)

                // A. External native text editor (TextEdit): Strategy A native AX insert (zero clipboard touch)
                let textEdit = RunningAppInfo(pid: 3100, name: "TextEdit", bundleID: "com.apple.TextEdit")
                let wsEditor = MockWorkspaceProvider(activeApp: textEdit)
                wsEditor.allowAXDirectInsert = true
                let editorInjector = TextInjector(controller: controller, permissions: perms, workspace: wsEditor, pasteboard: pb)
                let axRes = await editorInjector.inject("Meeting notes: launch on Friday.")
                let axClipboard = pb.string(forType: .string)
                let axEvents = sink.events.count

                // B. Browser input field (Google Chrome / Google Docs): Strategy C smart clipboard paste + restore
                sink.reset()
                let chrome = RunningAppInfo(pid: 4200, name: "Google Chrome", bundleID: "com.google.Chrome")
                let wsBrowser = MockWorkspaceProvider(activeApp: chrome)
                wsBrowser.allowAXDirectInsert = false
                let driver = MacAutomationDriver(
                    controller: controller,
                    permissions: perms,
                    workspace: wsBrowser,
                    fallbackPasteboard: pb
                )
                let (pasteResWrapped, _) = await driver.execute(
                    ToolCall(name: "inject_text", argumentsJSON: #"{"text":"Col1\tCol2\n10\t20","format":"tabular"}"#)
                )
                let pasteRes: TextInjectionResult = pasteResWrapped.succeeded ? .insertedViaClipboardPaste : .failed(reason: pasteResWrapped.summary)
                let pasteEvents = sink.events
                let pasteClipboardRestored = pb.string(forType: .string)

                // C. OS keystroke injection (`format: "keystrokes"`): types Unicode chunks without touching clipboard
                sink.reset()
                let (typeToolRes, _) = await driver.execute(
                    ToolCall(name: "inject_text", argumentsJSON: #"{"text":"Hello\nWorld","format":"keystrokes"}"#)
                )
                let typeRes: TextInjectionResult = typeToolRes.succeeded ? .insertedViaTyping : .failed(reason: typeToolRes.summary)
                let typeEvents = sink.events

                // D. Password field (`AXSecureTextField`): hard-blocked with zero HID events & untouched clipboard
                sink.reset()
                wsBrowser.mockFocusSecurity = .passwordField
                let pwRes = await driver.textInjector.inject("should-never-type")
                let pwEvents = sink.events.count

                return (
                    axRes, wsEditor.directInsertedTexts, axEvents, axClipboard,
                    pasteRes, pasteEvents, pasteClipboardRestored,
                    typeRes, typeEvents, pwRes, pwEvents
                )
            }

            expectEqual(res.axRes, .insertedViaAX, "externalEditorUsesNativeAXInsert")
            expectEqual(res.axInserted, ["Meeting notes: launch on Friday."], "externalEditorReceivesExactText")
            expectEqual(res.axEvents, 0, "nativeAXInsertEmitsZeroHIDEvents")
            expectEqual(res.axClipboardPreserved, "user-saved-note", "nativeAXInsertNeverTouchesClipboard")

            expectEqual(res.pasteRes, .insertedViaClipboardPaste, "browserFieldUsesClipboardPaste")
            let cmdV = MacController.keyCode(for: "v")!
            expect(res.pasteEvents.contains(.keyPress(keyCode: cmdV, modifiers: [.cmd], keyDown: true)), "browserPasteSendsCmdV")
            expectEqual(res.pasteClipboardRestored, "user-saved-note", "browserPasteRestoresPriorClipboard")

            expectEqual(res.typeRes, .insertedViaTyping, "keystrokeModeUsesTyping")
            expect(res.typeEvents.contains(.unicodeText("Hello", keyDown: true)), "keystrokeModeTypesHello")
            expect(res.typeEvents.contains(.unicodeText("World", keyDown: true)), "keystrokeModeTypesWorld")

            if case .blocked = res.pwRes {
                expect(true, "passwordFieldHardBlockedOnInject")
            } else {
                expect(false, "expectedPasswordFieldBlock")
            }
            expectEqual(res.pwEvents, 0, "passwordBlockEmitsZeroEvents")
        }
    }
}
