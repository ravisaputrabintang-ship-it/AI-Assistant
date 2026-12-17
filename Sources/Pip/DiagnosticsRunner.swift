import AppKit
import PipCore
import PipEngine
import PipUI

/// Handles developer CLI launch flags (`--gemini-selftest`, `--control-selftest`, `--control-probe`, `--panel-demo`, `--bubble-demo`)
/// cleanly outside `AppDelegate`.
@MainActor
enum DiagnosticsRunner {
    private static let demoPanel = ApprovalPanelController()

    /// Returns true if a diagnostic flag took ownership of the app launch (caller should skip normal UI setup).
    static func handleLaunchArgs(settings: PipSettings, keyStore: GeminiKeyStore, overlay: OverlayController) -> Bool {
        let args = CommandLine.arguments
        if args.contains("--gemini-selftest") {
            Task { @MainActor in
                await GeminiSelfTest.run(settings: settings, keyStore: keyStore)
                PipLog.flush()
                NSApp.terminate(nil)
            }
            return true
        }
        if args.contains("--control-selftest") {
            Task { @MainActor in
                await ControlSelfTest.run(settings: settings, keyStore: keyStore)
                PipLog.flush()
                NSApp.terminate(nil)
            }
            return true
        }
        if args.contains("--control-probe") {
            Task { @MainActor in
                await ControlProbe.run()
                PipLog.flush()
                NSApp.terminate(nil)
            }
            return true
        }
        if let i = args.firstIndex(of: "--panel-demo"), i + 1 < args.count {
            let path = args[i + 1]
            Task { @MainActor in
                let title = "Monthly budget template"
                let steps = ["Open the Monthly budget template in Google Sheets",
                             "Type the income and rent rows into column A",
                             "Fill in the totals with a formula",
                             "Check the numbers add up"]
                let note = "Nothing happens until you click Do it. Esc stops at any time."
                PipLog.info("panel-demo render=\(ApprovalPanelController.renderPNG(title: title, lines: steps, note: note, to: path))")
                let result = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                    demoPanel.show(title: title, lines: steps, note: note, timeout: 15) { c.resume(returning: $0) }
                }
                PipLog.info("panel-demo result=\(result)")
                PipLog.flush()
                NSApp.terminate(nil)
            }
            return true
        }
        if args.contains("--bubble-demo") {
            let steps: [(TimeInterval, BubblePhase)] = [
                (0.5, .listening(wakePhrase: "Pip")),
                (2.5, .transcribing),
                (4.0, .runningTool(name: "get_weather", detail: "Jakarta")),
                (6.0, .answer(text: "It's currently **29°C** and partly cloudy in Jakarta.", language: "English", heard: "What's the weather?", brain: "online")),
            ]
            for (delay, phase) in steps {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    overlay.show(phase)
                }
            }
        }
        return false
    }
}
