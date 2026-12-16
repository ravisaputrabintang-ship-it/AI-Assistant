import AppKit
import CoreGraphics
import Foundation
import PipCore
import PipEngine

/// Deterministic unit and integration test suites for Requirements 1 & 4A:
/// - Universal OS-Level GUI & Input Control (window focus, mouse/keyboard/scroll/drag dispatch, permission fallbacks)
/// - Direct Intent Execution (active-window intent routing, atomic OS fast-path, destructive-only confirmation gate)
enum AutomationIntegrationChecks {
    static func run() {
        runWindowFocusDetectionChecks()
        runUniversalInputDispatchChecks()
        runPermissionFallbackChecks()
        runDirectIntentAndDestructiveGateChecks()
    }

    // MARK: 1. Window Focus Detection & App Category Inference

    private static func runWindowFocusDetectionChecks() {
        Harness.run("WindowFocusDetection") {
            expectEqual(
                ActiveWindowContext.inferCategory(bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Poster Design - Canva - Google Chrome"),
                .browserWebApp(site: "Canva"),
                "chromeCanvaCategory"
            )
            expectEqual(
                ActiveWindowContext.inferCategory(bundleID: "company.thebrowser.Browser", appName: "Arc", windowTitle: "Hero Layout – Figma"),
                .browserWebApp(site: "Figma"),
                "arcFigmaCategory"
            )
            expectEqual(
                ActiveWindowContext.inferCategory(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Q4 Budget - Google Sheets"),
                .browserWebApp(site: "Google Sheets"),
                "safariSheetsCategory"
            )
            expectEqual(
                ActiveWindowContext.inferCategory(bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Inbox (3) - Gmail"),
                .messagingOrMail,
                "chromeGmailCategory"
            )
            expectEqual(
                ActiveWindowContext.inferCategory(bundleID: "com.lemon.lvoverseas", appName: "CapCut", windowTitle: "Project 12"),
                .videoOrCreativeEditor,
                "capCutCategory"
            )
            expectEqual(
                ActiveWindowContext.inferCategory(bundleID: "com.blackmagic-design.DaVinciResolve", appName: "DaVinci Resolve", windowTitle: "Color Grade"),
                .videoOrCreativeEditor,
                "daVinciCategory"
            )
            expectEqual(
                ActiveWindowContext.inferCategory(bundleID: "net.whatsapp.WhatsApp", appName: "WhatsApp", windowTitle: "Alex"),
                .messagingOrMail,
                "whatsAppCategory"
            )
            expectEqual(
                ActiveWindowContext.inferCategory(bundleID: "com.hnc.Discord", appName: "Discord", windowTitle: "#design"),
                .messagingOrMail,
                "discordCategory"
            )
            expectEqual(
                ActiveWindowContext.inferCategory(bundleID: "com.microsoft.VSCode", appName: "Visual Studio Code", windowTitle: "PipCoordinator.swift"),
                .codeOrTerminal,
                "vsCodeCategory"
            )
            expectEqual(
                ActiveWindowContext.inferCategory(bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Downloads"),
                .productivityOrNative,
                "finderCategory"
            )

            let editingCtx = ActiveWindowContext(
                appName: "Google Chrome",
                bundleID: "com.google.Chrome",
                windowTitle: "Poster Design - Canva",
                focusedElementRole: "AXTextField",
                focusedElementLabel: "Heading"
            )
            expect(editingCtx.isFocusedTextEditable, "textFieldIsEditable")
            expect(editingCtx.promptSummary().contains("Browser Web App (Canva)"), "promptSummaryIncludesCanva")

            let buttonCtx = ActiveWindowContext(
                appName: "Finder",
                bundleID: "com.apple.finder",
                windowTitle: "Desktop",
                focusedElementRole: "AXButton"
            )
            expect(!buttonCtx.isFocusedTextEditable, "buttonNotTextEditable")

            let env = ContextEnvelope(
                timestamp: Date(timeIntervalSince1970: 1_797_300_000),
                timeZoneIdentifier: "Asia/Jakarta",
                osDescription: "macOS 27.2",
                windowContext: editingCtx,
                preloadedUISummary: "App: Google Chrome\n[1] Button \"Text\" (120,300)",
                locationSummary: "Jakarta, Indonesia"
            )
            let block = env.promptBlock()
            expect(block.contains("Browser Web App (Canva)"), "envelopeEmbedsWindowContext")
            expect(block.contains("[1] Button \"Text\""), "envelopeEmbedsPreloadedUI")

            // End-to-end focus_window raising a specific window title via MockWorkspaceProvider
            let (okFocus, raisedTitles, missingFocus) = try runMainActorBlocking { () async -> (Bool, [String], Bool) in
                let chrome = RunningAppInfo(pid: 4242, name: "Google Chrome", bundleID: "com.google.Chrome")
                let capcut = RunningAppInfo(pid: 5151, name: "CapCut", bundleID: "com.lemon.lvoverseas")
                let ws = MockWorkspaceProvider(activeApp: capcut)
                ws.apps = [capcut, chrome]
                ws.windowsByPID[chrome.pid] = ["Inbox - Gmail", "Poster Design - Canva - Google Chrome"]

                let sink = RecordingInputEventSink()
                let driver = MacAutomationDriver(
                    controller: MacController(sink: sink),
                    permissions: MockPermissionChecker(),
                    workspace: ws
                )
                let focusCanva = ToolCall(name: "focus_window", argumentsJSON: #"{"app_name":"Chrome","window_title":"Canva"}"#)
                let (res1, _) = await driver.execute(focusCanva)

                let focusMissing = ToolCall(name: "focus_window", argumentsJSON: #"{"app_name":"Chrome","window_title":"NonexistentTab"}"#)
                let (res2, _) = await driver.execute(focusMissing)
                return (res1.succeeded, ws.raisedWindowTitles, res2.succeeded)
            }
            expect(okFocus, "focusWindowMatchesCanva")
            expectEqual(raisedTitles, ["Poster Design - Canva - Google Chrome"], "raisedExactCanvaWindow")
            expect(!missingFocus, "focusWindowFailsForMissingTitle")
        }
    }

    // MARK: 2. Universal Input Dispatch Integration Tests

    private static func runUniversalInputDispatchChecks() {
        Harness.run("UniversalInputDispatch") {
            let (events, markers, allOK) = try runMainActorBlocking { () async -> ([DispatchedInputEvent], [Int64], Bool) in
                let sink = RecordingInputEventSink()
                let perms = MockPermissionChecker(accessibility: true, postEvent: true, screenRecording: true)
                let chrome = RunningAppInfo(pid: 4242, name: "Google Chrome", bundleID: "com.google.Chrome")
                let ws = MockWorkspaceProvider(activeApp: chrome)
                let driver = MacAutomationDriver(
                    controller: MacController(sink: sink),
                    permissions: perms,
                    workspace: ws
                )

                // Simulate a secondary display on the left (-1920..0, 0..1080) + semantic UI snapshot
                let secondaryBounds = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
                driver.setLastScreenshot(Screenshot(jpeg: Data([0xFF, 0xD8]), pixelWidth: 1920, pixelHeight: 1080,
                                                    displayID: 2, displayBounds: secondaryBounds, ms: 12))
                driver.setLastSnapshot(UISnapshot(
                    appName: "Google Chrome",
                    bundleID: "com.google.Chrome",
                    windowTitle: "Poster Design - Canva",
                    elements: [
                        UIElementNode(id: 1, role: "Button", title: "Add a heading", frame: CGRect(x: -1700, y: 240, width: 160, height: 40)),
                        UIElementNode(id: 2, role: "ScrollArea", title: "Elements Sidebar", frame: CGRect(x: -1850, y: 400, width: 200, height: 500)),
                    ]
                ))

                var ok = true
                let calls: [ToolCall] = [
                    // 1. Hover element_id=1 -> center (-1620, 260)
                    ToolCall(name: "ui_move_mouse", argumentsJSON: #"{"element_id":1,"target":"Add a heading"}"#),
                    // 2. Shift+Cmd triple-click at normalized [500, 500] on secondary display -> (-960, 540)
                    ToolCall(name: "ui_click", argumentsJSON: #"{"y":500,"x":500,"target":"Canvas layer","modifiers":["shift","cmd"],"click_count":3}"#),
                    // 3. Double-click element_id=1
                    ToolCall(name: "ui_double_click", argumentsJSON: #"{"element_id":1,"target":"Add a heading"}"#),
                    // 4. Right-click at [250, 250] -> (-1440, 270)
                    ToolCall(name: "ui_right_click", argumentsJSON: #"{"y":250,"x":250,"target":"Canvas background"}"#),
                    // 5. Option+Drag from [500, 250] to [500, 750] -> (-1440, 540) to (-480, 540)
                    ToolCall(name: "ui_drag", argumentsJSON: #"{"from_y":500,"from_x":250,"to_y":500,"to_x":750,"modifiers":["option"]}"#),
                    // 6. Pane-targeted scroll over element_id=2 (center -1750, 650), down 6 lines
                    ToolCall(name: "ui_scroll", argumentsJSON: #"{"direction":"down","amount":6,"element_id":2,"unit":"line"}"#),
                    // 7. Pixel-unit horizontal scroll right by 40
                    ToolCall(name: "ui_scroll", argumentsJSON: #"{"direction":"right","amount":40,"unit":"pixel"}"#),
                    // 8. Comma-separated multi-chord shortcut sequence ("cmd+a, delete")
                    ToolCall(name: "ui_keys", argumentsJSON: #"{"keys":"cmd+a, delete"}"#),
                    // 9. Typing text with Tab and Return
                    ToolCall(name: "ui_type", argumentsJSON: #"{"text":"Hi\tOK\n"}"#),
                    // 10. System media play/pause
                    ToolCall(name: "system_control", argumentsJSON: #"{"command":"media_play_pause"}"#),
                ]
                for call in calls {
                    let (res, _) = await driver.execute(call)
                    if !res.succeeded { ok = false }
                }
                return (sink.events, sink.recordedMarkers, ok)
            }

            expect(allOK, "allUniversalInputToolsSucceeded")
            expect(markers.allSatisfy { $0 == MacController.eventMarker } && !markers.isEmpty, "everyEventStampedWithPipMarker")

            expect(events.contains(.mouseMove(CGPoint(x: -1620, y: 260))), "dispatchedHoverByElementID")
            expect(events.contains(.mouseClick(point: CGPoint(x: -960, y: 540), button: .left, clickCount: 3, modifiers: [.shift, .cmd])), "dispatchedModifierTripleClickOnSecondaryDisplay")
            expect(events.contains(.mouseClick(point: CGPoint(x: -1620, y: 260), button: .left, clickCount: 2, modifiers: [])), "dispatchedDoubleClick")
            expect(events.contains(.mouseClick(point: CGPoint(x: -1440, y: 270), button: .right, clickCount: 1, modifiers: [])), "dispatchedRightClick")
            expect(events.contains(.mouseDrag(from: CGPoint(x: -1440, y: 540), to: CGPoint(x: -480, y: 540), steps: 10, modifiers: [.option])), "dispatchedOptionDrag")
            expect(events.contains(.scroll(point: CGPoint(x: -1750, y: 650), deltaY: -6, deltaX: 0, isPixel: false)), "dispatchedPaneTargetedLineScroll")
            expect(events.contains(.scroll(point: nil, deltaY: 0, deltaX: -40, isPixel: true)), "dispatchedPixelHorizontalScroll")

            let cmdA = MacController.keyCode(for: "a")!
            let delKey = MacController.keyCode(for: "delete")!
            expect(events.contains(.keyPress(keyCode: cmdA, modifiers: [.cmd], keyDown: true)), "dispatchedSequenceCmdADown")
            expect(events.contains(.keyPress(keyCode: delKey, modifiers: [], keyDown: true)), "dispatchedSequenceDeleteDown")
            expect(events.contains(.unicodeText("Hi", keyDown: true)), "dispatchedUnicodeTextHi")
            expect(events.contains(.unicodeText("OK", keyDown: true)), "dispatchedUnicodeTextOK")
            expect(events.contains(.mediaKey(16)), "dispatchedMediaPlayPause")
        }
    }

    // MARK: 3. Permission Checks & Graceful Fallbacks

    private static func runPermissionFallbackChecks() {
        Harness.run("PermissionFallbacks") {
            let pbName = NSPasteboard.Name("pip-perm-fallback-\(UUID().uuidString)")
            let results = try runMainActorBlocking { () async -> (
                clickRes: ToolExecutionResult,
                typeRes: ToolExecutionResult,
                eventsEmitted: Int,
                openAppOK: Bool,
                openURLOK: Bool,
                injectRes: ToolExecutionResult,
                clipboardText: String?,
                inspectNoAXRes: ToolExecutionResult,
                inspectNoAXHasShot: Bool,
                inspectCanvasRes: ToolExecutionResult,
                inspectCanvasHasShot: Bool,
                captureNoSRRes: ToolExecutionResult
            ) in
                let pb = NSPasteboard(name: pbName)
                defer { pb.releaseGlobally() }
                pb.clearContents()

                let sink = RecordingInputEventSink()
                let perms = MockPermissionChecker(accessibility: false, postEvent: false, screenRecording: true)
                let chrome = RunningAppInfo(pid: 4242, name: "Google Chrome", bundleID: "com.google.Chrome")
                let ws = MockWorkspaceProvider(activeApp: chrome)
                ws.apps = [chrome]
                ws.mockSnapshot = UISnapshot(appName: "Google Chrome", bundleID: "com.google.Chrome",
                                             windowTitle: "Poster Design - Canva", elements: [])

                let fakeShot = Screenshot(jpeg: Data([0xFF, 0xD8, 0xFF]), pixelWidth: 1440, pixelHeight: 900,
                                          displayID: 1, displayBounds: CGRect(x: 0, y: 0, width: 1440, height: 900), ms: 10)
                let driver = MacAutomationDriver(
                    controller: MacController(sink: sink),
                    permissions: perms,
                    workspace: ws,
                    fallbackPasteboard: pb,
                    screenCaptureOverride: { fakeShot }
                )

                // Input tools must emit 0 HID events and surface `.accessibility` missing permission
                let (clickRes, _) = await driver.execute(ToolCall(name: "ui_click", argumentsJSON: #"{"y":500,"x":500,"target":"Button"}"#))
                let (typeRes, _) = await driver.execute(ToolCall(name: "ui_type", argumentsJSON: #"{"text":"hello"}"#))
                let eventsCount = sink.events.count

                // Non-AX tools (`open_app`, `open_url`) still succeed when Accessibility is off
                let (openAppRes, _) = await driver.execute(ToolCall(name: "open_app", argumentsJSON: #"{"app_name":"Chrome"}"#))
                let (openURLRes, _) = await driver.execute(ToolCall(name: "open_url", argumentsJSON: #"{"url":"https://www.canva.com"}"#))

                // `inject_text` falls back cleanly to copying into the clipboard when Accessibility is off
                let (injectRes, _) = await driver.execute(ToolCall(name: "inject_text", argumentsJSON: #"{"text":"Sounds good, see you at 3!"}"#))
                let clipText = pb.string(forType: .string)

                // `inspect_active_ui` falls back to visual screenshot when Accessibility is off
                let (inspectNoAXRes, inspectNoAXShot) = await driver.execute(ToolCall(name: "inspect_active_ui", argumentsJSON: "{}"))

                // Enable Accessibility, but Canva canvas exposes 0 semantic elements -> still triggers visual fallback
                perms.accessibility = true
                let (inspectCanvasRes, inspectCanvasShot) = await driver.execute(ToolCall(name: "inspect_active_ui", argumentsJSON: "{}"))

                // Disable Screen Recording -> `capture_screen` reports `.screenRecording` missing permission
                perms.screenRecording = false
                let (captureNoSRRes, _) = await driver.execute(ToolCall(name: "capture_screen", argumentsJSON: "{}"))

                return (
                    clickRes, typeRes, eventsCount, openAppRes.succeeded, openURLRes.succeeded,
                    injectRes, clipText, inspectNoAXRes, inspectNoAXShot != nil,
                    inspectCanvasRes, inspectCanvasShot != nil, captureNoSRRes
                )
            }

            expect(!results.clickRes.succeeded && results.clickRes.missingPermission == .accessibility, "clickBlockedWithoutAX")
            expect(!results.typeRes.succeeded && results.typeRes.missingPermission == .accessibility, "typeBlockedWithoutAX")
            expectEqual(results.eventsEmitted, 0, "zeroHIDEventsWhenAXMissing")
            expect(results.openAppOK && results.openURLOK, "openAppAndURLWorkWithoutAX")

            expect(results.injectRes.succeeded && results.injectRes.usedFallback, "injectTextUsesClipboardFallback")
            expectEqual(results.injectRes.missingPermission, .accessibility, "injectFallbackReportsMissingAX")
            expectEqual(results.clipboardText, "Sounds good, see you at 3!", "clipboardContainsFallbackText")

            expect(results.inspectNoAXRes.succeeded && results.inspectNoAXRes.usedFallback && results.inspectNoAXHasShot, "inspectFallsBackToVisualShotWithoutAX")
            expectEqual(results.inspectNoAXRes.missingPermission, .accessibility, "inspectNoAXReportsMissingAX")

            expect(results.inspectCanvasRes.succeeded && results.inspectCanvasRes.usedFallback && results.inspectCanvasHasShot, "inspectCanvaEmptyAXFallsBackToVisualShot")
            expectEqual(results.inspectCanvasRes.missingPermission, nil, "inspectCanvasHasNoMissingPerm")

            expect(!results.captureNoSRRes.succeeded && results.captureNoSRRes.missingPermission == .screenRecording, "captureReportsMissingScreenRecording")
        }
    }

    // MARK: 4. Direct Intent Routing & Destructive-Only Confirmation Gate

    private static func runDirectIntentAndDestructiveGateChecks() {
        Harness.run("DirectIntentRouting") {
            let canvaCtx = ActiveWindowContext(appName: "Google Chrome", bundleID: "com.google.Chrome", windowTitle: "Poster - Canva")
            let capCutCtx = ActiveWindowContext(appName: "CapCut", bundleID: "com.lemon.lvoverseas", windowTitle: "Promo Cut")
            let whatsAppCtx = ActiveWindowContext(appName: "WhatsApp", bundleID: "net.whatsapp.WhatsApp", windowTitle: "Maya")
            let vsCodeCtx = ActiveWindowContext(appName: "Visual Studio Code", bundleID: "com.microsoft.VSCode", windowTitle: "main.swift")

            // Direct visual/UI commands keep screenshot, preload UI snapshot, and disable web search drift
            let canvaPlan = IntentContextRouter.route(utterance: "Add a heading saying Launch Day", windowContext: canvaCtx)
            expect(canvaPlan.attachScreenshot && canvaPlan.preloadUISnapshot && !canvaPlan.enableSearchGrounding && canvaPlan.localFastPath == nil, "canvaAddHeadingPlan")

            let capCutPlan = IntentContextRouter.route(utterance: "Split clip at the playhead", windowContext: capCutCtx)
            expect(capCutPlan.attachScreenshot && capCutPlan.preloadUISnapshot && !capCutPlan.enableSearchGrounding, "capCutSplitPlan")

            let replyPlan = IntentContextRouter.route(utterance: "Reply sounds good", windowContext: whatsAppCtx)
            expect(replyPlan.attachScreenshot && replyPlan.preloadUISnapshot && !replyPlan.enableSearchGrounding, "whatsAppReplyPlan")

            // Short contextual command inside Canva inherits active-window context
            let shortCanva = IntentContextRouter.route(utterance: "Make it bigger", windowContext: canvaCtx)
            expect(shortCanva.attachScreenshot && shortCanva.preloadUISnapshot && !shortCanva.enableSearchGrounding, "shortContextualCanvaCommand")

            // Pure utility / general knowledge drops screenshot and keeps search grounding
            let weatherPlan = IntentContextRouter.route(utterance: "What's the weather in Tokyo?", windowContext: canvaCtx)
            expect(!weatherPlan.attachScreenshot && !weatherPlan.preloadUISnapshot && weatherPlan.enableSearchGrounding, "weatherDropsScreenshot")

            let triviaPlan = IntentContextRouter.route(utterance: "Who invented Swift?", windowContext: canvaCtx)
            expect(!triviaPlan.attachScreenshot && !triviaPlan.preloadUISnapshot && triviaPlan.enableSearchGrounding, "triviaDropsScreenshot")

            // Atomic OS local fast-path (<50 ms, zero LLM needed)
            let openSafari = IntentContextRouter.route(utterance: "Open Safari", windowContext: canvaCtx)
            expectEqual(openSafari.localFastPath?.name, "open_app", "fastPathOpenSafari")
            expectEqual(openSafari.localFastPath?.stringArg("app_name"), "Safari", "fastPathSafariArg")

            let politeChrome = IntentContextRouter.route(utterance: "Can you open my Chrome?", windowContext: nil)
            expectEqual(politeChrome.localFastPath?.name, "open_app", "fastPathPoliteOpenChrome")
            expectEqual(politeChrome.localFastPath?.stringArg("app_name"), "Google Chrome", "fastPathPoliteChromeAlias")

            let politeVSCode = IntentContextRouter.route(utterance: "Please launch vscode", windowContext: nil)
            expectEqual(politeVSCode.localFastPath?.name, "open_app", "fastPathPoliteVSCode")
            expectEqual(politeVSCode.localFastPath?.stringArg("app_name"), "Visual Studio Code", "fastPathVSCodeAlias")

            let focusCapCut = IntentContextRouter.route(utterance: "Switch to CapCut", windowContext: canvaCtx)
            expectEqual(focusCapCut.localFastPath?.name, "focus_window", "fastPathFocusCapCut")
            expectEqual(focusCapCut.localFastPath?.stringArg("app_name"), "CapCut", "fastPathCapCutArg")

            let mutePlan = IntentContextRouter.route(utterance: "Mute volume", windowContext: vsCodeCtx)
            expectEqual(mutePlan.localFastPath?.name, "system_control", "fastPathMute")
            expectEqual(mutePlan.localFastPath?.stringArg("command"), "mute_toggle", "fastPathMuteArg")

            // Compound commands must NOT trigger single-action fast-path
            let compound = IntentContextRouter.route(utterance: "Open Safari and search for Canva", windowContext: vsCodeCtx)
            expectEqual(compound.localFastPath, nil, "compoundBypassesFastPath")
        }

        Harness.run("DestructiveActionGate") {
            let canvaCtx = ActiveWindowContext(appName: "Google Chrome", bundleID: "com.google.Chrome", windowTitle: "Poster - Canva")
            let capCutCtx = ActiveWindowContext(appName: "CapCut", bundleID: "com.lemon.lvoverseas", windowTitle: "Edit")
            let whatsAppCtx = ActiveWindowContext(appName: "WhatsApp", bundleID: "net.whatsapp.WhatsApp", windowTitle: "Maya")
            let vsCodeCtx = ActiveWindowContext(appName: "Visual Studio Code", bundleID: "com.microsoft.VSCode", windowTitle: "App.swift")

            // SAFE reversible actions execute with ZERO friction in `.direct` mode
            expectEqual(ExecutionPolicy.evaluate(call: ToolCall(name: "ui_click", argumentsJSON: #"{"target":"Add a heading"}"#), mode: .direct, windowContext: canvaCtx), .allowDirect, "canvaHeadingDirect")
            expectEqual(ExecutionPolicy.evaluate(call: ToolCall(name: "ui_click", argumentsJSON: #"{"target":"Share button"}"#), mode: .direct, windowContext: canvaCtx), .allowDirect, "canvaSharePopoverDirect")
            expectEqual(ExecutionPolicy.evaluate(call: ToolCall(name: "ui_click", argumentsJSON: #"{"target":"Export"}"#), mode: .direct, windowContext: capCutCtx), .allowDirect, "capCutExportDirect")
            expectEqual(ExecutionPolicy.evaluate(call: ToolCall(name: "ui_move_mouse", argumentsJSON: #"{"y":300,"x":400,"target":"Timeline handle"}"#), mode: .direct, windowContext: capCutCtx), .allowDirect, "moveMouseDirect")
            expectEqual(ExecutionPolicy.evaluate(call: ToolCall(name: "ui_keys", argumentsJSON: #"{"keys":"cmd+a, delete"}"#), mode: .direct, windowContext: canvaCtx), .allowDirect, "selectAllBackspaceDirect")
            expectEqual(ExecutionPolicy.evaluate(call: ToolCall(name: "ui_keys", argumentsJSON: #"{"keys":"cmd+return"}"#), mode: .direct, windowContext: vsCodeCtx), .allowDirect, "cmdReturnDirectInVSCode")

            // DESTRUCTIVE / IRREVERSIBLE actions ALWAYS require confirmation even in `.direct` mode
            let gatedCalls: [(String, ToolCall, ActiveWindowContext?)] = [
                ("deleteFile", ToolCall(name: "ui_click", argumentsJSON: #"{"target":"Delete file"}"#), nil),
                ("moveToTrash", ToolCall(name: "ui_click", argumentsJSON: #"{"target":"Move to Trash"}"#), nil),
                ("sendWhatsApp", ToolCall(name: "ui_click", argumentsJSON: #"{"target":"Send"}"#), whatsAppCtx),
                ("publishPost", ToolCall(name: "ui_click", argumentsJSON: #"{"target":"Publish"}"#), canvaCtx),
                ("payCheckout", ToolCall(name: "ui_click", argumentsJSON: #"{"target":"Checkout and Pay"}"#), nil),
                ("overwriteWork", ToolCall(name: "ui_click", argumentsJSON: #"{"target":"Overwrite"}"#), capCutCtx),
                ("dontSave", ToolCall(name: "ui_click", argumentsJSON: #"{"target":"Don't Save"}"#), capCutCtx),
                ("cmdDelete", ToolCall(name: "ui_keys", argumentsJSON: #"{"keys":"cmd+delete"}"#), nil),
                ("cmdQuit", ToolCall(name: "ui_keys", argumentsJSON: #"{"keys":"cmd+q"}"#), canvaCtx),
                ("cmdReturnInWhatsApp", ToolCall(name: "ui_keys", argumentsJSON: #"{"keys":"cmd+return"}"#), whatsAppCtx),
                ("seqWithCmdDelete", ToolCall(name: "ui_keys", argumentsJSON: #"{"keys":"cmd+a, cmd+delete"}"#), nil),
                ("explicitAmbiguity", ToolCall(name: "request_confirmation", argumentsJSON: #"{"reason":"Two files match","proposed_action":"Delete report.pdf"}"#), nil),
            ]
            for (label, call, ctx) in gatedCalls {
                if case .requireConfirmation = ExecutionPolicy.evaluate(call: call, mode: .direct, windowContext: ctx) {
                    expect(true, "gates_\(label)")
                } else {
                    expect(false, "expectedConfirmationFor_\(label)")
                }
            }

            // Hard-block password field even in `.direct` mode
            let pwVerdict = ExecutionPolicy.evaluate(
                call: ToolCall(name: "ui_type", argumentsJSON: #"{"text":"secret"}"#),
                mode: .direct,
                windowContext: canvaCtx,
                focusSecurity: .passwordField
            )
            if case .block = pwVerdict {
                expect(true, "hardBlocksPasswordTyping")
            } else {
                expect(false, "shouldHardBlockPasswordTyping")
            }

            // Prompt & Tool schema sanity checks
            let prompt = PromptBuilder.systemPrompt(languageName: "English", directExecution: true)
            expect(prompt.contains("ZERO-FRICTION") && prompt.contains("ui_move_mouse") && prompt.contains("request_confirmation"), "promptHasZeroFrictionAndTools")

            let decls = ToolRegistry.geminiFunctionDeclarations(weatherEnabled: true, screenControlEnabled: true)
            let names = Set(decls.compactMap { $0["name"] as? String })
            expect(names.contains("ui_move_mouse") && names.contains("request_confirmation"), "toolDeclarationsIncludeNewTools")
        }
    }
}
