import AppKit
import ApplicationServices
import CoreGraphics
import PipCore
import PipEngine

enum ControlChecks {
    static func run() {
        Harness.run("ControlPoint") {
            let p = ControlPoint.parsePoint2D(#"{"point_2d":[250,750],"label":"A1"}"#)
            expect(p?.0 == 250 && p?.1 == 750, "parses point_2d")
            expect(ControlPoint.parsePoint2D(#"POINT {"point_2d": [ 12.5 , 900 ]}"#)?.0 == 12.5, "spaces and decimals")
            expect(ControlPoint.parsePoint2D("no point here") == nil, "nil without point_2d")
            let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
            expectEqual(ControlPoint.screenPoint((500, 500), order: .xy, displayBounds: main), CGPoint(x: 720, y: 450), "centre")
            let left = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
            expectEqual(ControlPoint.screenPoint((0, 0), order: .xy, displayBounds: left), CGPoint(x: -1920, y: -200), "display left/above main")
            expectEqual(ControlPoint.screenPoint((1000, 1000), order: .xy, displayBounds: left), CGPoint(x: 0, y: 880), "far corner")
            let square = CGRect(x: 0, y: 0, width: 1000, height: 1000)
            expectEqual(ControlPoint.screenPoint((250, 750), order: .yx, displayBounds: square), CGPoint(x: 750, y: 250), "yx swaps")
            expectEqual(ControlPoint.imagePoint((1000, 1000), order: .xy, imageSize: CGSize(width: 1024, height: 640)), CGPoint(x: 1024, y: 640), "image corner")
        }

        Harness.run("KeyCombo") {
            expectEqual(KeyCombo.parse("Cmd+B"), KeyCombo(key: "b", modifiers: [.cmd]), "cmd+b")
            expectEqual(KeyCombo.parse("command+shift+v"), KeyCombo(key: "v", modifiers: [.cmd, .shift]), "aliases")
            expectEqual(KeyCombo.parse("enter"), KeyCombo(key: "return", modifiers: []), "enter→return")
            expectEqual(KeyCombo.parse("⌘+⌥+esc"), KeyCombo(key: "escape", modifiers: [.cmd, .option]), "symbol aliases")
            expectEqual(KeyCombo.parse("backspace"), KeyCombo(key: "delete", modifiers: []), "backspace→delete")
            expect(KeyCombo.parse("cmd+banana") == nil && KeyCombo.parse("cmd+a+b") == nil && KeyCombo.parse("cmd") == nil, "bad combos")
            expect(KeyCombo.parse("") == nil, "empty")
            expectEqual(KeyCombo.parse("shift+cmd+q")!.description, "cmd+shift+q", "description order")
            expectEqual(KeyCombo.parse("ctrl+option+cmd+shift+f5")!.description, "cmd+ctrl+option+shift+f5", "all modifiers")
        }

        Harness.run("ControlProtocol") {
            let plan = ControlProtocol.plan(fromReply: "Sure.\nPLAN {\"goal\":\"Budget\",\"steps\":[\"Click A1\",\"Paste table\"]}")
            expectEqual(plan, ControlPlan(goal: "Budget", steps: ["Click A1", "Paste table"]), "plan line")
            expect(ControlProtocol.plan(fromReply: "PLAN {\"goal\":\"x\",\"steps\":[]}") == nil, "no steps → nil")
            expect(ControlProtocol.plan(fromReply: "PLAN {\"goal\":\"\",\"steps\":[\"a\"]}") == nil, "empty goal → nil")
            expect(ControlProtocol.plan(fromReply: "PLAN {\"goal\":\"x\",\"steps\":[\"a\",\"\"]}") == nil, "empty step → nil")
            let eleven = (1...11).map { "\"s\($0)\"" }.joined(separator: ",")
            expect(ControlProtocol.plan(fromReply: "PLAN {\"goal\":\"x\",\"steps\":[\(eleven)]}") == nil, "11 steps → nil")
            expect(ControlProtocol.plan(fromReply: "No plan here") == nil, "no plan line")
            expectEqual(ControlProtocol.paste(fromReply: "Here.\nPASTE {\"text\":\"a\\tb\\n1\\t2\"}"), "a\tb\n1\t2", "paste line")
            expect(ControlProtocol.paste(fromReply: "PASTE {\"text\":\"\"}") == nil, "empty paste")

            // The local model often writes raw newlines and tabs inside the JSON string.
            let raw = "Here.\nPASTE {\"text\":\"a\tb\n1\t2\"}"
            expectEqual(ControlProtocol.paste(fromReply: raw), "a\tb\n1\t2", "paste with raw tab/newline")
            let rawPlan = "Ok.\nPLAN {\"goal\":\"Make\nit\",\"steps\":[\"One\",\"Two\"]}"
            expectEqual(ControlProtocol.plan(fromReply: rawPlan), ControlPlan(goal: "Make\nit", steps: ["One", "Two"]), "plan with raw newline")
            expectEqual(AnswerText.visible(raw), "Here.", "visible stops at PASTE")
            expectEqual(AnswerText.visible("Hi.\nPOINT {\"point_2d\":[1,2]}\nAnd more."), "Hi.\nAnd more.", "visible drops POINT only")

            expectEqual(ControlProtocol.action(fromReply: "```json\n{\"action\":\"keys\",\"keys\":\"cmd+b\"}\n```"), .keys(KeyCombo(key: "b", modifiers: [.cmd])), "fenced")
            expectEqual(ControlProtocol.action(fromReply: "Next: {\"action\":\"click\",\"point_2d\":[120,40]} ok"), .click(120, 40, target: nil), "prose around")
            expect(ControlProtocol.action(fromReply: "{\"action\":\"click\",\"point_2d\":[1200,40]}") == nil, "out of range")
            expect(ControlProtocol.action(fromReply: "{\"action\":\"click\",\"point_2d\":[1,2,3]}") == nil, "three numbers")
            expect(ControlProtocol.action(fromReply: "{\"action\":\"type\",\"text\":\"\"}") == nil, "empty text")
            expectEqual(ControlProtocol.action(fromReply: "{\"action\":\"type\",\"text\":\"hi\"}"), .type("hi"), "type")
            expectEqual(ControlProtocol.action(fromReply: "{\"action\":\"paste\",\"text\":\"a\tb\n1\t2\"}"), .paste("a\tb\n1\t2"), "paste with raw tab/newline")
            expectEqual(ControlProtocol.action(fromReply: "{\"action\":\"scroll\",\"direction\":\"down\",\"amount\":50}"), .scroll(.down, 10), "clamped")
            expectEqual(ControlProtocol.action(fromReply: "{\"action\":\"scroll\",\"direction\":\"up\"}"), .scroll(.up, 3), "default amount")
            expectEqual(ControlProtocol.action(fromReply: "{\"action\":\"done\",\"summary\":\"All set\"}"), .done("All set"), "done")
            expectEqual(ControlProtocol.action(fromReply: "{\"action\":\"done\"}"), .done(""), "done without summary")
            expectEqual(ControlProtocol.action(fromReply: "{\"action\":\"ask\",\"reason\":\"Send it?\"}"), .ask("Send it?"), "ask")
            expect(ControlProtocol.action(fromReply: "{\"action\":\"ask\",\"reason\":\"\"}") == nil, "ask needs reason")
            expect(ControlProtocol.action(fromReply: "{\"action\":\"keys\",\"keys\":\"cmd+banana\"}") == nil, "bad keys")
            expect(ControlProtocol.action(fromReply: "{\"action\":\"explode\"}") == nil, "unknown action")
            expect(ControlProtocol.action(fromReply: "I think you should click it") == nil, "no JSON")
            expect(ControlProtocol.action(fromReply: "{\"action\":\"type\",\"text\":\"a}b\"}") == .type("a}b"), "brace inside string")

            expectEqual(ControlAction.type("secret words").logDescription, "type len=12", "no text in logs")
            expectEqual(ControlAction.paste("abc").logDescription, "paste len=3", "paste log")
            expectEqual(ControlAction.keys(KeyCombo(key: "b", modifiers: [.cmd])).logDescription, "keys cmd+b", "keys log")
            expectEqual(ControlAction.click(120, 40.5, target: nil).logDescription, "click 120,40.5 target=0", "click log")
            let clickJSON = { (extra: String) in "{\"action\":\"click\",\"point_2d\":[120,40]\(extra)}" }
            expectEqual(ControlProtocol.action(fromReply: clickJSON(",\"target\":\"  Share button \"")), .click(120, 40, target: "Share button"), "target trimmed")
            expectEqual(ControlProtocol.action(fromReply: clickJSON("")), .click(120, 40, target: nil), "target missing")
            expectEqual(ControlProtocol.action(fromReply: clickJSON(",\"target\":42")), .click(120, 40, target: nil), "target not a string")
            expectEqual(ControlProtocol.action(fromReply: clickJSON(",\"target\":\"   \"")), .click(120, 40, target: nil), "target blank")
            expectEqual(ControlProtocol.action(fromReply: clickJSON(",\"target\":\"\(String(repeating: "a", count: 100))\"")),
                        .click(120, 40, target: String(repeating: "a", count: 80)), "target clipped to 80")
            let withTarget = ControlAction.click(1, 2, target: "Share secret")
            expectEqual(withTarget.logDescription, "click 1,2 target=12", "log has the target length")
            expect(!withTarget.logDescription.contains("Share") && !withTarget.logDescription.contains("secret"), "no target text in logs")
            expect(withTarget.promptDescription.contains("target \"Share secret\""), "prompt line has the target")
            expect(!ControlAction.click(1, 2, target: nil).promptDescription.contains("target"), "no target, no mention")
            expectEqual(ControlAction.scroll(.down, 3).logDescription, "scroll down 3", "scroll log")
            expectEqual(ControlAction.done("secret").logDescription, "done", "done log")
            expectEqual(ControlAction.ask("secret").logDescription, "ask", "ask log")
            expect(ControlAction.type(String(repeating: "x", count: 200)).promptDescription.count < 120, "prompt text cut")
        }

        Harness.run("TypingChunks") {
            expectEqual(ControlText.typingChunks("Month\tIncome\r\nJan"),
                        [.text("Month"), .key("tab"), .text("Income"), .key("return"), .text("Jan")], "tabs and returns")
            expectEqual(ControlText.typingChunks("a\n\nb"), [.text("a"), .key("return"), .key("return"), .text("b")], "double newline")
            expectEqual(ControlText.typingChunks(""), [], "empty")
        }

        Harness.run("ControlPrompt") {
            expect(ControlPrompt.systemPrompt.contains("{\"action\":\"click\",\"point_2d\":[y,x],"), "click form y first")
            expect(ControlPrompt.systemPrompt.contains("{\"action\":\"click\",\"point_2d\":[y,x],\"target\":\"<what you click, 2-5 words>\"}"), "click form has the target")
            expect(ControlPrompt.systemPrompt.contains("Always name the click target in \"target\", like \"Share button\" or \"cell B2\"."), "target line")
            expect(ControlPrompt.systemPrompt.contains("y from the top edge and x from the left edge, both normalized to 0–1000"), "order sentence")
            let sp = ControlPrompt.systemPrompt
            for line in ["Prefer keys, type and paste; use click only when no key works.",
                         "In type, \\t presses Tab and \\n presses Return.",
                         "In a spreadsheet, a cell you type into stays in edit mode until Tab or Return, so end typed cell text with \\t or \\n.",
                         "To fill several cells, make sure no cell is being edited, select the top-left cell, then paste the header and all rows together in one paste: tab-separated, one row per line."] {
                expect(sp.split(separator: "\n").contains(Substring(line)), "step prompt line: \(line.prefix(30))")
            }
            expect(!sp.contains("\t"), "no real tab in the step prompt")
            expect(!sp.contains("paste tables as tab-separated rows"), "old prefer line gone")
            let plan = ControlPlan(goal: "Budget", steps: ["Click A1", "Paste table"])
            let m = ControlPrompt.messages(plan: plan, done: [], approvedReason: nil, screenshotBase64: "AAA", languageName: "Indonesian")
            expectEqual(m.count, 2, "system + user")
            expectEqual(m[1].images ?? [], ["AAA"], "screenshot attached")
            expect(m[1].content.contains("1. Click A1") && m[1].content.contains("Nothing yet."), "numbered steps, nothing yet")
            let m2 = ControlPrompt.messages(plan: plan, done: ["keys cmd+b"], approvedReason: "Send it?", screenshotBase64: "AAA", languageName: "English")
            expect(m2[1].content.contains("Done so far:") && m2[1].content.contains("keys cmd+b") && m2[1].content.contains("The user approved: Send it?"), "done and approved")
        }

        Harness.run("ActionIntent") {
            expect(ActionIntent.looksLikeDoRequest("make a monthly budget template in this sheet"), "en do")
            expect(ActionIntent.looksLikeDoRequest("Buatkan template anggaran bulanan di sheet ini"), "id do")
            expect(!ActionIntent.looksLikeDoRequest("write me a poem about rain"), "no place word")
            expect(!ActionIntent.looksLikeDoRequest("what is in this sheet?"), "no verb")
        }

        Harness.run("MachineLines") {
            expect(AnswerText.isMachineLine("PLAN {}") && AnswerText.isMachineLine("  PASTE {}") && !AnswerText.isMachineLine("Plan your day"), "machine lines")
            expect(AnswerText.isMachineLine("POINT {}") && AnswerText.isMachineLine("PLAN{\"a\":1}"), "point and brace")
            expect(!AnswerText.isMachineLine("PLANNING ahead") && !AnswerText.isMachineLine("PASTEL colours"), "words that start with the marker")
        }

        Harness.run("ControlRun") {
            let ok = ControlFacts(frontmostIsTarget: true, focus: .notSecure, labelAtClick: nil)
            var run = ControlRun()
            let bold = ControlAction.keys(KeyCombo.parse("cmd+b")!)
            expectEqual(run.check(bold, facts: ok), .perform, "plain shortcut")
            expectEqual(run.check(.keys(KeyCombo.parse("cmd+q")!), facts: ok), .askUser("This shortcut can close or delete things: cmd+q"), "risky shortcut")
            expectEqual(run.check(.type("x"), facts: ControlFacts(frontmostIsTarget: true, focus: .passwordField, labelAtClick: nil)), .stop("That's a password field. Please type it yourself."), "password field")
            let sec = ControlFacts(frontmostIsTarget: true, focus: .passwordField, labelAtClick: nil)
            let on = ControlFacts(frontmostIsTarget: true, focus: .secureInputOn, labelAtClick: nil)
            let unk = ControlFacts(frontmostIsTarget: true, focus: .unknown, labelAtClick: nil)
            expectEqual(run.check(.type("x"), facts: on), .stop("Secure typing is on, so a password box may be selected somewhere. Click out of it, then ask me again."), "secure input copy")
            expectEqual(run.check(.paste("x"), facts: unk), .stop("I couldn't check which field is selected, so I stopped to be safe."), "unknown copy")
            expectEqual(run.check(.keys(KeyCombo.parse("tab")!), facts: on), .perform, "secure input + tab")
            expectEqual(run.check(.keys(KeyCombo.parse("a")!), facts: unk), .stop("I couldn't check which field is selected, so I stopped to be safe."), "unknown + keys a")
            expectEqual(ControlRules.secureMessage(.notSecure), nil, "no copy when not secure")
            let pw = ControlDecision.stop("That's a password field. Please type it yourself.")
            expectEqual(run.check(.keys(KeyCombo.parse("a")!), facts: sec), pw, "secure + keys a")
            expectEqual(run.check(.keys(KeyCombo.parse("cmd+v")!), facts: sec), pw, "secure + keys cmd+v")
            expectEqual(run.check(.keys(KeyCombo.parse("tab")!), facts: sec), .perform, "secure + tab")
            expectEqual(run.check(.keys(KeyCombo.parse("shift+tab")!), facts: sec), .perform, "secure + shift+tab")
            expectEqual(run.check(.paste("x"), facts: ControlFacts(frontmostIsTarget: true, focus: .passwordField, labelAtClick: nil)), .stop("That's a password field. Please type it yourself."), "password field paste")
            expectEqual(run.check(.click(1, 1, target: nil), facts: ControlFacts(frontmostIsTarget: true, focus: .notSecure, labelAtClick: "Send")), .askUser("This looks like a \"Send\" button."), "risky label")
            expectEqual(run.check(.click(1, 1, target: nil), facts: ControlFacts(frontmostIsTarget: true, focus: .notSecure, labelAtClick: "Sender name")), .perform, "whole words only")
            let clickAt = { (target: String?) in ControlAction.click(1, 1, target: target) }
            expectEqual(run.check(clickAt("Share button"), facts: ok), .askUser("I'm about to click \"Share button\"."), "risky target, no AX label")
            expectEqual(run.check(clickAt("Share button"), facts: ControlFacts(frontmostIsTarget: true, focus: .notSecure, labelAtClick: "Send")),
                        .askUser("This looks like a \"Send\" button."), "risky AX label wins over target")
            expectEqual(run.check(clickAt("cell B2"), facts: ok), .perform, "harmless target")
            expectEqual(run.check(clickAt("共有ボタン"), facts: ok), .askUser("I'm about to click \"共有ボタン\"."), "CJK risky word in target")
            var clicks = ControlRun()
            clicks.recordPerformed(clickAt("A")); clicks.recordPerformed(clickAt("B"))
            expectEqual(clicks.check(clickAt("C"), facts: ok), .askUser("I'm repeating the same step."), "same point, different targets repeat")
            clicks.recordPerformed(.click(2, 2, target: nil))
            expectEqual(clicks.check(clickAt("C"), facts: ok), .perform, "different point is not a repeat")
            expect(ControlRules.isRiskyLabel("Hapus baris") && ControlRules.isRiskyLabel("送信する") && !ControlRules.isRiskyLabel("Bold"), "languages")
            expect(ControlRules.isRiskyLabel("Sign out") && ControlRules.isRiskyLabel("SEND now") && ControlRules.isRiskyLabel("Delete"), "phrases and case")
            expectEqual(run.check(bold, facts: ControlFacts(frontmostIsTarget: false, focus: .notSecure, labelAtClick: nil)), .askUser("Another app is in front."), "other app")
            run.recordPerformed(bold); run.recordPerformed(bold)
            expectEqual(run.check(bold, facts: ok), .askUser("I'm repeating the same step."), "third repeat")
            var mixed = ControlRun()
            mixed.recordPerformed(.type("a")); mixed.recordPerformed(bold)
            expectEqual(mixed.check(bold, facts: ok), .perform, "only one of the last two matches")
            var full = ControlRun(); for i in 0..<25 { full.recordPerformed(.type("\(i)")) }
            expectEqual(full.check(.type("z"), facts: ok), .stop("I reached 25 actions and stopped."), "cap")
            var stopped = ControlRun(); stopped.stop()
            expectEqual(stopped.check(.done("x"), facts: ok), .stop("stopped"), "stop wins over everything")
            expectEqual(ControlRun().check(.done("Made the table."), facts: ok), .finish("Made the table."), "done")
            var c24 = ControlRun(); for i in 0..<24 { c24.recordPerformed(.type("\(i)")) }
            expectEqual(c24.check(bold, facts: ok), .perform, "24 performed still performs")
            expectEqual(full.check(.keys(KeyCombo.parse("cmd+q")!), facts: ok), .stop("I reached 25 actions and stopped."), "cap before risky ask")
            expectEqual(full.check(.done("ok"), facts: ok), .finish("ok"), "done at the cap")
            expectEqual(ControlRules.riskyShortcuts.count, 11, "risky set complete")
            expectEqual(ControlRun().check(.keys(KeyCombo.parse("ctrl+cmd+q")!), facts: ok), .askUser("This shortcut can close or delete things: cmd+ctrl+q"), "ctrl+cmd+q")
            expectEqual(ControlRun().check(.ask("Which sheet?"), facts: ok), .askUser("Which sheet?"), "ask")
        }

        Harness.run("ControlTextClip") {
            expectEqual(ControlText.clip("Open the sheet"), "Open the sheet", "short stays")
            expectEqual(ControlText.clip("a\nb"), "a b", "line break becomes space")
            let long = ControlText.clip(String(repeating: "x", count: 300))
            expect(long.count == 120 && long.hasSuffix("…"), "long is cut to 120 with ellipsis")
            expectEqual(ControlText.clip(String(repeating: "y", count: 120)), String(repeating: "y", count: 120), "exactly 120 stays")
        }

        Harness.run("PasteRows") {
            expectEqual(ControlText.pasteRows("a\tb\nc\td"), ["a | b", "c | d"], "tabs become pipes")
            expectEqual(ControlText.pasteRows("1\n2\n3\n4\n5"), ["1", "2", "3", "4", "5"], "5 rows, no more line")
            expectEqual(ControlText.pasteRows("1\n2\n3\n4\n5\n6"), ["1", "2", "3", "4", "5", "\u{2026} and 1 more rows"], "6 rows")
            expectEqual(ControlText.pasteRows("1\n2\n3\n4\n5\n6\n7\n"), ["1", "2", "3", "4", "5", "\u{2026} and 2 more rows"], "7 rows, trailing newline ignored")
            expectEqual(ControlText.pasteRows("a\r\nb\r\n"), ["a", "b"], "CRLF and empty trailing line")
            expectEqual(ControlText.pasteRows(String(repeating: "x", count: 300)).first?.count, 120, "row clipped")
            expectEqual(ControlText.pasteRows(""), [], "empty")
        }

        Harness.run("KeyCodes") {
            for k in KeyCombo.allowedKeys { expect(MacController.keyCode(for: k) != nil, "key code for \(k)") }
            expect(MacController.keyCode(for: "escape") == 53, "esc is 53")
        }

        Harness.run("Pasteboard") {
            let pb = NSPasteboard(name: NSPasteboard.Name("pip-checks-\(UUID().uuidString)"))
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setData(Data([0x89, 0x50, 0x4E, 0x47]), forType: .png)
            item.setString("<b>hi</b>", forType: .html)
            pb.writeObjects([item])
            let snap = MacController.snapshot(pb)
            pb.clearContents(); pb.setString("temporary", forType: .string)
            MacController.restore(snap, to: pb)
            expect(pb.data(forType: .png) == Data([0x89, 0x50, 0x4E, 0x47]) && pb.string(forType: .html) == "<b>hi</b>", "image and rich text come back")
            expect(pb.string(forType: .string) == nil, "temporary text gone")
            pb.releaseGlobally()
        }

        Harness.run("ControlTurn") {
            // Plan panel: numbered, capped at 8 with "+N more", each line clipped.
            let three = ControlTurn.planLines(["Click A1", "Type the header", "Make it bold"])
            expectEqual(three, ["1. Click A1", "2. Type the header", "3. Make it bold"], "numbered plan lines")
            let ten = ControlTurn.planLines((1...10).map { "Step \($0)" })
            expectEqual(ten.count, 9, "8 steps + more line")
            expectEqual(ten[7], "8. Step 8", "eighth step shown")
            expectEqual(ten[8], "+2 more", "rest counted")
            expectEqual(ControlTurn.planLines((1...8).map { "s\($0)" }).count, 8, "exactly 8: no more line")
            let longStep = ControlTurn.planLines([String(repeating: "w", count: 300) + "\nsecond line"])[0]
            expect(longStep.count <= 124 && longStep.hasSuffix("…") && !longStep.contains("\n"), "step clipped")

            // Asks: a Pip check shows the reason and the next action; a model ask only its reason.
            let bold = ControlAction.keys(KeyCombo.parse("cmd+q")!)
            expectEqual(ControlTurn.askLines(reason: "This shortcut can close or delete things: cmd+q", pending: bold),
                        ["This shortcut can close or delete things: cmd+q", "Next: keys cmd+q"], "check ask lines")
            expectEqual(ControlTurn.askLines(reason: "Share with Ana?", pending: nil), ["Share with Ana?"], "model ask lines")
            let pageLabel = "This looks like a \"" + String(repeating: "Send ", count: 60) + "\" button."
            expect(ControlTurn.askLines(reason: pageLabel, pending: nil)[0].count == 120, "page label clipped")
            expect(ControlTurn.askLines(reason: "x", pending: .type(String(repeating: "t", count: 300)))[1].count <= 120, "next line clipped")

            // Unparsable reply: the bad reply goes back as the model's turn, then the one-line note.
            let base = [ChatMessage(role: "system", content: "S"), ChatMessage(role: "user", content: "U", images: ["IMG"])]
            let retry = ControlTurn.retryMessages(base, badReply: "Sure! I will click.")
            expectEqual(retry.count, 4, "two messages added")
            expectEqual(Array(retry.prefix(2)), base, "base kept (with the screenshot)")
            expectEqual(retry[2], ChatMessage(role: "assistant", content: "Sure! I will click."), "bad reply as assistant")
            expectEqual(retry[3], ChatMessage(role: "user", content: "Reply with one JSON object only."), "retry note verbatim")

            // Working bubble: step never past the plan's length; label is the plan step at min(performed, last).
            let steps = ["A", "B", "C"]
            expect(ControlTurn.working(performed: 0, steps: steps) == (1, "A"), "first turn")
            expect(ControlTurn.working(performed: 2, steps: steps) == (3, "C"), "third turn")
            expect(ControlTurn.working(performed: 7, steps: steps) == (3, "C"), "more actions than steps")

            // End messages.
            for r in ["esc", "user-key", "user-click", "hotkey"] {
                expectEqual(ControlTurn.stopMessage(reason: r, performed: 4), "Stopped.", "user stop \(r)")
            }
            expectEqual(ControlTurn.stopMessage(reason: "cancelled", performed: 2), "Cancelled.", "cancelled")
            expectEqual(ControlTurn.stopMessage(reason: "gemini-timeout", performed: 3), "Gemini didn't answer, so I stopped after 3 actions.", "gemini error")
            expectEqual(ControlTurn.stopMessage(reason: "gemini-error:network:-1009", performed: 1), "Gemini didn't answer, so I stopped after 1 action.", "singular")
            expectEqual(ControlTurn.stopMessage(reason: "quota", performed: 0), "Gemini's free limit was reached, so I stopped after 0 actions.", "quota")
            expectEqual(ControlTurn.stopMessage(reason: "internet off", performed: 2), "Allow Internet was turned off, so I stopped after 2 actions.", "internet off")
            expectEqual(ControlTurn.stopMessage(reason: "offline", performed: 5), "The internet connection dropped, so I stopped after 5 actions.", "offline")

            // Which stop reason a Gemini error stands for.
            expectEqual(ControlTurn.stopReason(for: GeminiError.failure(.quota)), "quota", "quota reason")
            expectEqual(ControlTurn.stopReason(for: GeminiError.blocked), "internet off", "blocked → internet off")
            expectEqual(ControlTurn.stopReason(for: GeminiError.failure(.timeout)), "gemini-timeout", "timeout reason")
            expectEqual(ControlTurn.stopReason(for: GeminiError.noKey), "gemini-no-key", "no key reason")
            expectEqual(ControlTurn.stopReason(for: URLError(.badURL)), "gemini-unknown", "other error")

            // After Do it on a Pip-check ask: the re-check decides perform / ask once more / stop.
            let other = "Another app is in front."
            let delete = "This looks like a \"Delete\" button."
            let otherStop = ControlAfterApproval.stop(reason: "other-app", message: "The app I was working in isn't in front, so I stopped after 2 actions.")
            expectEqual(ControlTurn.afterApproval(approved: other, reasked: false, frontmostIsTarget: true,
                                                  recheck: .askUser(delete), performed: 2),
                        .ask(delete), "another app approved, then a risky label → ask with the label")
            expectEqual(ControlTurn.afterApproval(approved: delete, reasked: true, frontmostIsTarget: true,
                                                  recheck: .askUser(delete), performed: 2),
                        .perform, "same reason again → perform")
            expectEqual(ControlTurn.afterApproval(approved: other, reasked: false, frontmostIsTarget: true,
                                                  recheck: .askUser(other), performed: 2),
                        .perform, "the approved reason itself → perform")
            expectEqual(ControlTurn.afterApproval(approved: other, reasked: false, frontmostIsTarget: true,
                                                  recheck: .stop("That's a password field. Please type it yourself."), performed: 2),
                        .stop(reason: "check", message: "That's a password field. Please type it yourself."), "re-check stop → stop")
            expectEqual(ControlTurn.afterApproval(approved: delete, reasked: true, frontmostIsTarget: true,
                                                  recheck: .askUser("I'm repeating the same step."), performed: 2),
                        .perform, "second approval, another new ask → perform (no loop)")
            expectEqual(ControlTurn.afterApproval(approved: delete, reasked: true, frontmostIsTarget: true,
                                                  recheck: .stop("I reached 25 actions and stopped."), performed: 2),
                        .stop(reason: "check", message: "I reached 25 actions and stopped."), "second approval, stop still wins")
            expectEqual(ControlTurn.afterApproval(approved: other, reasked: false, frontmostIsTarget: false,
                                                  recheck: .askUser(other), performed: 2),
                        otherStop, "target still not in front → stop")
            expectEqual(ControlTurn.afterApproval(approved: delete, reasked: true, frontmostIsTarget: false,
                                                  recheck: .askUser(other), performed: 2),
                        otherStop, "second approval, frontmost fails again → stop")
            expectEqual(ControlTurn.afterApproval(approved: "x", reasked: false, frontmostIsTarget: true,
                                                  recheck: .perform, performed: 0),
                        .perform, "clean re-check → perform")

            // The model's summary is clipped before it is shown or spoken; an empty one says "Done.".
            expectEqual(ControlTurn.summary(""), "Done.", "empty summary")
            expectEqual(ControlTurn.summary("Made the\nheader."), "Made the header.", "summary one line")
            expect(ControlTurn.summary(String(repeating: "z", count: 500)).count == 200, "summary clipped to 200")
        }

        Harness.run("PasteWait") {
            // R16: a stop (the run's task cancelled) must not cut the wait after ⌘V short, or the clipboard
            // would be restored before the app read Pip's text and ⌘V could paste the user's own clipboard.
            let (elapsed, wasCancelled) = try runBlocking { () -> (Duration, Bool) in
                let inner = Task { () -> (Duration, Bool) in
                    let start = ContinuousClock.now
                    await MacController.sleepIgnoringCancellation(for: .milliseconds(200))
                    return (ContinuousClock.now - start, Task.isCancelled)
                }
                inner.cancel()
                return await inner.value
            }
            expect(wasCancelled, "the waiting task was cancelled")
            expect(elapsed >= .milliseconds(190), "the wait ran in full while cancelled")
        }

        Harness.run("SecureDecision") {
            func d(_ on: Bool = false, focus: AXError = .success, roleErr: AXError = .success, role: String? = "AXTextField",
                   subErr: AXError = .success, sub: String? = nil) -> FocusSecurity {
                MacController.secureDecision(secureInputOn: on, focusError: focus, roleError: roleErr, role: role,
                                             subroleError: subErr, subrole: sub)
            }
            expectEqual(d(true, role: "AXSecureTextField"), .passwordField, "secure input on + AX password field")
            expectEqual(d(true), .secureInputOn, "secure input on + ordinary field")
            expectEqual(d(true, focus: .noValue), .secureInputOn, "secure input on + nothing focused")
            expectEqual(d(true, sub: "AXSecureTextField"), .passwordField, "secure input on + secure subrole")
            expectEqual(d(true, roleErr: .cannotComplete), .secureInputOn, "secure input on + role read error")
            expectEqual(d(subErr: .cannotComplete), .unknown, "secure input off + subrole cannotComplete")
            expectEqual(d(focus: .cannotComplete), .unknown, "focus read error")
            expectEqual(d(roleErr: .cannotComplete), .unknown, "role read error")
            expectEqual(d(subErr: .attributeUnsupported), .notSecure, "subrole attributeUnsupported (System Settings outline)")
            expectEqual(d(subErr: .noValue), .notSecure, "subrole noValue")
            expectEqual(d(focus: .noValue), .notSecure, "nothing focused, secure input off")
            expectEqual(d(role: "AXSecureTextField"), .passwordField, "role AXSecureTextField")
            expectEqual(d(sub: "AXSecureTextField"), .passwordField, "subrole AXSecureTextField")
            expectEqual(d(sub: "AXSearchField"), .notSecure, "ordinary subrole")
        }

        Harness.run("PromptBuilderControl") {
            let base = PromptBuilder.systemPrompt(languageName: "English")
            expectEqual(PromptBuilder.systemPrompt(languageName: "English", canAct: false, canPaste: false), base, "unchanged when off")
            let act = PromptBuilder.systemPrompt(languageName: "English", canAct: true)
            expect(act.hasPrefix(base + " If the user asks you to do something on their screen") && act.contains("PLAN {\"goal\"") && act.hasSuffix("For a table in a spreadsheet, plan one paste of the whole table, header included."), "act sentence")
            let paste = PromptBuilder.systemPrompt(languageName: "English", canPaste: true)
            expect(paste.hasSuffix("PASTE {\"text\":\"...\"} where table columns are separated by \\t and rows by \\n."), "paste sentence")
        }
    }
}
