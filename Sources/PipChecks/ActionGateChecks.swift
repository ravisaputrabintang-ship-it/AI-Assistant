import Foundation
import PipCore

/// Contracts for asking before Pip types or clicks, and for never reporting a failed task as done.
@MainActor
enum ActionGateChecks {
    static func run() {
        Harness.run("AskBeforeTypingOrClicking") {
            for name in ["inject_text", "ui_click", "ui_type", "ui_keys", "ui_drag", "ui_double_click", "ui_right_click"] {
                let verdict = ExecutionPolicy.evaluate(call: ToolCall(name: name, argumentsJSON: "{}"), mode: .confirmMultiStep)
                if case .requirePlanApproval = verdict { expect(true, "\(name) asks") } else { expect(false, "\(name) must ask") }
            }
            for name in ["open_app", "system_control", "ui_scroll", "ui_move_mouse"] {
                expectEqual(ExecutionPolicy.evaluate(call: ToolCall(name: name, argumentsJSON: "{}"), mode: .confirmMultiStep),
                            .allowDirect, "\(name) needs no approval")
            }
            let send = ToolCall(name: "ui_click", argumentsJSON: #"{"target":"Send"}"#)
            if case .requireConfirmation = ExecutionPolicy.evaluate(call: send, mode: .confirmMultiStep) {
                expect(true, "destructive click still asks every time")
            } else { expect(false, "destructive click must not be covered by one approval") }
        }

        Harness.run("OneYesPerRequest") {
            var approval = PlanApproval()
            expect(approval.answer(turn: 1) == nil, "not asked yet")
            approval.record(true, turn: 1)
            expect(approval.answer(turn: 1) == true, "yes covers the rest of the request")
            expect(approval.answer(turn: 2) == nil, "yes does not carry to the next request")
            approval.record(false, turn: 2)
            expect(approval.answer(turn: 2) == false, "no is remembered for the request")
        }

        Harness.run("AskModeMigration") {
            let suite = "pip.gate.checks.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suite) else { return expect(false, "defaults suite") }
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = PipSettings(defaults: defaults)
            expectEqual(settings.executionMode, .confirmMultiStep, "asking is the default")
            settings.executionMode = .direct
            settings.migrateExecutionModeToAsk()
            expectEqual(settings.executionMode, .confirmMultiStep, "old silent direct is replaced once")
            settings.executionMode = .direct
            settings.migrateExecutionModeToAsk()
            expectEqual(settings.executionMode, .direct, "a later choice of direct is kept")
        }

        Harness.run("ClosingMessage") {
            func close(_ text: String = "", tools: Int = 1, failure: String? = nil, end: ToolLoopEnd = .finished) -> String? {
                ToolLoopOutcome.closingMessage(replyText: text, toolCount: tools, lastFailure: failure, end: end)
            }
            expectEqual(close(), "Done.", "success with no text")
            expectEqual(close("All set."), nil, "model text speaks for itself")
            expectEqual(close(failure: "No Export button."), "I couldn't finish: No Export button.", "failure is not done")
            expect(close(end: .connectionLost)?.contains("isn't finished") == true, "lost connection")
            expect(close("Sure, doing it.", end: .connectionLost)?.contains("isn't finished") == true, "lost after talking")
            expect(close(end: .stepLimit)?.contains("may not be finished") == true, "step limit")
            expectEqual(close(tools: 0), "I didn't get an answer. Try again.", "nothing happened")
        }
    }
}

/// Gemini 3 and later reject a tool follow-up whose call lost its thought signature (HTTP 400).
@MainActor
enum ToolTurnChecks {
    static func run() {
        Harness.run("ThoughtSignatureRoundTrip") {
            let event = #"{"candidates":[{"content":{"parts":[{"functionCall":{"name":"ui_click","args":{}},"thoughtSignature":"SIG"},{"functionCall":{"name":"ui_keys","args":{}}}]}}]}"#
            let calls = GeminiProtocol.events(fromEvent: Data(event.utf8)).compactMap { event -> ToolCall? in
                if case .functionCall(let call) = event { return call }
                return nil
            }
            expectEqual(calls.first?.thoughtSignature, "SIG", "signatureParsed")
            expectEqual(calls.count, 2, "bothCallsParsed")

            let results = calls.map { ToolExecutionResult(callID: $0.id, toolName: $0.name, succeeded: true, summary: "ok") }
            let turns = GeminiProtocol.toolTurns(calls: calls, results: results)
            expectEqual(turns.count, 2, "oneModelTurnAndOneResponseTurnPerRound")
            let sent = turns.first?["parts"] as? [[String: Any]]
            expectEqual(sent?.count, 2, "parallelCallsStayTogether")
            expectEqual(sent?.first?["thoughtSignature"] as? String, "SIG", "signatureSentBack")
            expect(sent?.last?["thoughtSignature"] == nil, "noSignatureInvented")
        }
    }
}
