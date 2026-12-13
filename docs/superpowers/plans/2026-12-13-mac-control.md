# Pip Controls the Mac Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Pip can carry out an on-screen task (first case: filling a Google Sheets template) after one yes on a shown plan, keyboard first, online only, with a paste-only shortcut offline.

**Architecture:** Gemini proposes a `PLAN` line in its answer; an approval panel gets one **Do it**; a step loop then sends one screenshot per step to Gemini, which answers with one JSON action; Pip checks it against safety rules written in code and performs it with CGEvents. Pure logic (parsing, coordinates, rules, run limits) lives in PipCore with checks; I/O (events, Accessibility, clipboard, stop watcher) in PipEngine; panel and session wiring in the Pip app.

**Tech Stack:** Swift 6.4 (Command Line Tools, SwiftPM), AppKit/SwiftUI, CoreGraphics `CGEvent`, ApplicationServices (Accessibility), `NSEvent` global monitors, `NSPasteboard`, existing `GeminiClient` and `ScreenCapturer`.

**Spec:** `docs/superpowers/specs/2026-12-13-mac-control-design.md` (style picture: `docs/superpowers/specs/2026-12-13-chat-box-style.png`).

## Global Constraints

- Branch from `online-brain` (new branch `mac-control`); it merges after `online-brain`.
- No new dependencies. Swift + AppKit/SwiftUI only. Build: `./scripts/build-app.sh` (signs with "Pip Local Signing"). Checks: `swift run PipChecks`, must end `N checks, 0 failed`.
- $0: Gemini free tier only, same model and client as the online brain. Control runs only when the brain is online; never falls back to the local model during a run.
- Nothing is clicked, typed or pasted before the user clicks **Do it**. The panel has no default button (Return does nothing).
- Never type or paste into a secure text field (`AXSecureTextField`): stop and hand back to the user.
- Ask again (panel with the reason) before risky shortcuts, clicks on elements whose label holds a risky word, a model `ask`, a different app in front, or the same action 3 times in a row.
- Stop at once on Esc, Pip's hotkey, or any key press / mouse click not posted by Pip. If the stop watcher cannot be installed, the run does not start.
- At most 25 performed actions per run. Rate limit (`GeminiFailure.quota`): show "Waiting for Gemini's free limit…", wait 15 s, retry once, then stop with how far it got. Any other Gemini error stops the run.
- Clipboard: saved before every paste and restored after it.
- Logs: action kind, step number, coordinates, text *length* only — never typed/pasted text, never the API key. Screenshots stay in memory unless debug mode is on (existing rule).
- Accessibility is requested on the first **Do it**, never at launch. No Input Monitoring.
- Coordinates: `point_2d` 0–1000 of the screenshot → global top-left screen points through `Screenshot.displayBounds` (Retina- and multi-display-correct).
- Approval panel style: warm yellow body, thick black outline, rounded corners, black capsule buttons with yellow text (**Do it**, **Cancel**), small gold crown on the top-left corner; flat SwiftUI colours, no embedded image.
- Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **Second display / Retina:** a click on a display left of or above the main one must land where Gemini pointed. Pinned by `screenPoint` checks with a negative-origin display (Task 1).
2. **Esc while a Gemini request is in flight:** the reply that arrives after the stop must not be performed. Pinned by `ControlRun.stop()` → every later `check` returns `.stop` (Task 3), and the session re-checks `run.isStopped` after every await (Task 6).
3. **Gemini wraps the JSON in prose or a ```json fence:** must still parse; garbage must yield nil, not a guess. Pinned by `ControlProtocol.action` checks (Task 2).
4. **Clipboard holding an image or rich text before a paste:** must come back intact. Pinned by snapshot/restore checks on a private named pasteboard (Task 4).
5. **Typed text with line breaks or tabs (Sheets cells):** must become Return/Tab presses, not literal characters. Pinned by `ControlText.typingChunks` checks (Task 2).

---

### Task 1: Click-accuracy gate

Measures whether Gemini Flash-Lite aims well enough. **If the better point order hits fewer than 8 of 10 targets, stop the plan and report to the user.**

**Files:**
- Create: `Sources/PipCore/Control/ControlPoint.swift`
- Create: `Sources/Pip/ControlSelfTest.swift`
- Modify: `Sources/Pip/AppDelegate.swift` (launch flag `--control-selftest`, next to `--gemini-selftest`)
- Create: `Sources/PipChecks/ControlChecks.swift`; Modify: `Sources/PipChecks/main.swift` (call `ControlChecks.run()`)

**Interfaces:**
- Produces (PipCore):
  - `public enum PointOrder: Sendable { case xy, yx }`
  - `public enum ControlPoint { public static var order: PointOrder { get } }` — a `static let`, set from this task's result.
  - `public static func parsePoint2D(_ text: String) -> (Double, Double)?` — first `"point_2d"` followed by `[a, b]`, numbers in the order written.
  - `public static func imagePoint(_ raw: (Double, Double), order: PointOrder, imageSize: CGSize) -> CGPoint` — pixels, top-left origin.
  - `public static func screenPoint(_ raw: (Double, Double), order: PointOrder, displayBounds: CGRect) -> CGPoint` — global points.

- [ ] **Step 1: Create branch** — `git switch -c mac-control` (from `online-brain`).
- [ ] **Step 2: Write failing checks** in suite `"ControlPoint"`:

```swift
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
```

- [ ] **Step 3: Run** `swift run PipChecks` — expect compile failure (missing `ControlPoint`).
- [ ] **Step 4: Implement `ControlPoint`** (`order` starts as `.xy`).
- [ ] **Step 5: Run** `swift run PipChecks` — expect `0 failed`.
- [ ] **Step 6: Implement `ControlSelfTest.run(settings:keyStore:)`** in the style of `GeminiSelfTest` (needs Allow Internet + saved key, logs lines starting `controltest`, then quits). It draws in code (NSBitmapImageRep, like `GeminiSelfTest.syntheticJPEG`) a **1024×640** JPEG of a fake spreadsheet window: a menu bar (File, Edit, View), a toolbar (Bold, Italic, Share buttons), a name box, column headers A–H, row numbers 1–20, grid lines, and two sheet tabs (Sheet1, Sheet2). It keeps each target's rectangle in image pixels. Ten targets: cell A1, cell C5, cell H20, column header D, row number 12, Bold button, Share button, File menu, name box, Sheet2 tab. For each, one request: `Give the point_2d of <target> in this image as {"point_2d":[x,y]} using 0–1000 coordinates (x from the left edge, y from the top edge). Reply with that JSON only.` Wait 5 s between requests (free per-minute limit). Log per target: `controltest <name> hit_xy=<bool> hit_yx=<bool> dist_xy=<px> dist_yx=<px>`, and finally `controltest hits xy=<n>/10 yx=<m>/10`. A reply without a point counts as a miss for both.
- [ ] **Step 7: Wire the flag** in `applicationDidFinishLaunching` exactly like `--gemini-selftest`.
- [ ] **Step 8: Build** `./scripts/build-app.sh` — expect "Built build/Pip.app (release), signed: Pip Local Signing".
- [ ] **Step 9: Run the gate (controller, with the user told first):** `open -n build/Pip.app --args --control-selftest`, then read the `controltest` lines in Pip's log. If macOS shows a Keychain prompt, the user clicks Always Allow. Only the synthetic image is sent.
- [ ] **Step 10: Decide.** Best order ≥ 8/10: set `ControlPoint.order` to it, add a comment with the measured numbers and date, re-run checks, commit. Otherwise: commit the self-test only, record the numbers in the ledger, **stop and report to the user.**
- [ ] **Step 11: Commit** `git add Sources/PipCore/Control/ControlPoint.swift Sources/Pip/ControlSelfTest.swift Sources/Pip/AppDelegate.swift Sources/PipChecks/ControlChecks.swift Sources/PipChecks/main.swift && git commit -m "Control: click-accuracy self-test and point mapping"`

---

### Task 2: Plans, actions, prompts and the do-request check

**Files:**
- Create: `Sources/PipCore/Control/ControlProtocol.swift` (types + parsing + typing chunks), `Sources/PipCore/Control/ControlPrompt.swift`, `Sources/PipCore/Control/ActionIntent.swift`
- Modify: `Sources/PipCore/LLM/PromptBuilder.swift`, `Sources/PipCore/LLM/AnswerText.swift`, `Sources/PipCore/TTS/SentenceSplitter.swift`, `Sources/PipEngine/LLM/ScreenRouterClient.swift`, `Sources/Pip/AppDelegate.swift` (`visibleText` uses `AnswerText.isMachineLine`)
- Test: `Sources/PipChecks/ControlChecks.swift` (new suites), existing `BrainChecks.swift` suite "ScreenRouterVia"

**Interfaces:**
- Consumes: `ControlPoint.parsePoint2D` (Task 1).
- Produces (PipCore):
  - `public struct ControlPlan: Equatable, Sendable { public let goal: String; public let steps: [String] }`
  - `public enum Modifier: String, CaseIterable, Sendable { case cmd, shift, option, ctrl }`
  - `public struct KeyCombo: Hashable, Sendable { public let key: String; public let modifiers: Set<Modifier>; public static let allowedKeys: [String]; public static func parse(_ s: String) -> KeyCombo? }`
  - `public enum ScrollDirection: String, Sendable { case up, down, left, right }`
  - `public enum ControlAction: Equatable, Sendable { case keys(KeyCombo), type(String), paste(String), click(Double, Double), scroll(ScrollDirection, Int), done(String), ask(String) }` with `var logDescription: String` (no text; `type len=12`) and `var promptDescription: String` (text cut to 80 chars).
  - `public enum ControlProtocol { static func plan(fromReply:) -> ControlPlan?; static func paste(fromReply:) -> String?; static func action(fromReply:) -> ControlAction? }`
  - `public enum TypingChunk: Equatable, Sendable { case text(String), key(String) }` and `public enum ControlText { static func typingChunks(_ s: String) -> [TypingChunk] }`
  - `public enum ControlPrompt { static let systemPrompt: String; static func messages(plan: ControlPlan, done: [String], approvedReason: String?, screenshotBase64: String, languageName: String) -> [ChatMessage] }`
  - `public enum ActionIntent { static func looksLikeDoRequest(_ q: String) -> Bool }`
  - `AnswerText.isMachineLine(_ line: Substring) -> Bool` (trimmed line starts with `POINT`, `PLAN` or `PASTE`)
  - `PromptBuilder.systemPrompt(languageName:withScreen:canAct:canPaste:)` and `PromptBuilder.messages(..., canAct: Bool = false, canPaste: Bool = false)`

Rules the implementer cannot guess:
- `KeyCombo.allowedKeys`: `a`–`z`, `0`–`9`, `return`, `tab`, `escape`, `delete`, `forwarddelete`, `space`, `up`, `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`, `f1`–`f12`, `-`, `=`, `[`, `]`, `;`, `'`, `,`, `.`, `/`, `\`, `` ` ``. Parse is case-insensitive, `+`-separated; aliases: `command`/`⌘`→cmd, `control`→ctrl, `alt`/`opt`/`⌥`→option, `enter`→return, `esc`→escape, `backspace`→delete. Exactly one non-modifier key; unknown → nil.
- `plan(fromReply:)`: the last line whose trimmed text starts with `PLAN ` followed by JSON `{"goal": String, "steps": [String]}`; nil unless goal non-empty and 1–10 non-empty steps.
- `paste(fromReply:)`: last line starting `PASTE ` with JSON `{"text": String}`, non-empty.
- `action(fromReply:)`: strip ``` fences, take the first balanced `{…}` object, decode `action` as one of `keys` (needs `keys` parseable), `type` / `paste` (non-empty `text`), `click` (`point_2d` two numbers each in 0…1000), `scroll` (`direction`, `amount` clamped to 1…10, default 3), `done` (`summary`, may be empty), `ask` (`reason` non-empty). Anything else → nil.
- `typingChunks`: `\n` → `.key("return")`, `\t` → `.key("tab")`, runs of other characters → `.text`; `\r\n` counts as one return.
- `PromptBuilder` new sentences (exact):
  - act: `If the user asks you to do something on their screen for them (type, fill in, make, add or change something), don't explain how: reply with one short sentence and end with one line: PLAN {"goal":"...","steps":["...","..."]} with 3 to 10 short steps in the user's language. Pip shows the plan and does it only after the user agrees.`
  - paste: `If the user asks you to put a table or text into their app, write it and end with one line: PASTE {"text":"..."} where table columns are separated by \t and rows by \n.`
- `ControlPrompt.systemPrompt` says: you control the user's Mac to finish the approved plan; one screenshot per turn; reply with exactly one JSON object and nothing else, chosen from the seven forms in the spec (section 3, list them verbatim with `point_2d` 0–1000, x from left, y from top — or y,x if Task 1 chose `.yx`); prefer `keys`, `type` and `paste` (tables as tab-separated rows) and use `click` only when no key works; use `ask` before anything outside the plan, and before sending, deleting, submitting, buying, paying, posting, publishing or sharing; never type passwords (use `ask`); use `done` with a one-sentence summary in `<language>` when the goal is reached. The user message carries goal, numbered steps, `Done so far:` lines (or `Nothing yet.`), `The user approved: <reason>` when set, and the screenshot.
- `ActionIntent.looksLikeDoRequest`: true when the question has a do-verb **and** a place word. Verbs: put, fill, paste, type, insert, enter, add, make, create, write, format; masukkan, isi, isikan, tempel, ketik, tambahkan, buat, buatkan, tulis, tuliskan. Places: this, here, sheet, spreadsheet, cell, cells, doc, document, field, box, column, row, table, form; ini, sini, sel, kolom, baris, tabel, dokumen, formulir.
- `ScreenRouterClient.needsScreen(question:via:ask:)` (the online variant): after the keyword check, a do-request returns `(true, "do-request", ms)` without asking.

- [ ] **Step 1: Write failing checks** (suites "KeyCombo", "ControlProtocol", "TypingChunks", "ActionIntent", "MachineLines", plus one case in "ScreenRouterVia"):

```swift
expectEqual(KeyCombo.parse("Cmd+B"), KeyCombo(key: "b", modifiers: [.cmd]), "cmd+b")
expectEqual(KeyCombo.parse("command+shift+v"), KeyCombo(key: "v", modifiers: [.cmd, .shift]), "aliases")
expectEqual(KeyCombo.parse("enter"), KeyCombo(key: "return", modifiers: []), "enter→return")
expect(KeyCombo.parse("cmd+banana") == nil && KeyCombo.parse("cmd+a+b") == nil && KeyCombo.parse("cmd") == nil, "bad combos")

let plan = ControlProtocol.plan(fromReply: "Sure.\nPLAN {\"goal\":\"Budget\",\"steps\":[\"Click A1\",\"Paste table\"]}")
expectEqual(plan, ControlPlan(goal: "Budget", steps: ["Click A1", "Paste table"]), "plan line")
expect(ControlProtocol.plan(fromReply: "PLAN {\"goal\":\"x\",\"steps\":[]}") == nil, "no steps → nil")
expectEqual(ControlProtocol.paste(fromReply: "Here.\nPASTE {\"text\":\"a\\tb\\n1\\t2\"}"), "a\tb\n1\t2", "paste line")
expectEqual(ControlProtocol.action(fromReply: "```json\n{\"action\":\"keys\",\"keys\":\"cmd+b\"}\n```"), .keys(KeyCombo(key: "b", modifiers: [.cmd])), "fenced")
expectEqual(ControlProtocol.action(fromReply: "Next: {\"action\":\"click\",\"point_2d\":[120,40]} ok"), .click(120, 40), "prose around")
expect(ControlProtocol.action(fromReply: "{\"action\":\"click\",\"point_2d\":[1200,40]}") == nil, "out of range")
expect(ControlProtocol.action(fromReply: "{\"action\":\"type\",\"text\":\"\"}") == nil, "empty text")
expectEqual(ControlProtocol.action(fromReply: "{\"action\":\"scroll\",\"direction\":\"down\",\"amount\":50}"), .scroll(.down, 10), "clamped")
expect(ControlProtocol.action(fromReply: "I think you should click it") == nil, "no JSON")
expectEqual(ControlAction.type("secret words").logDescription, "type len=12", "no text in logs")

expectEqual(ControlText.typingChunks("Month\tIncome\r\nJan"), [.text("Month"), .key("tab"), .text("Income"), .key("return"), .text("Jan")], "tabs and returns")

expect(ActionIntent.looksLikeDoRequest("make a monthly budget template in this sheet"), "en do")
expect(ActionIntent.looksLikeDoRequest("Buatkan template anggaran bulanan di sheet ini"), "id do")
expect(!ActionIntent.looksLikeDoRequest("write me a poem about rain"), "no place word")
expect(!ActionIntent.looksLikeDoRequest("what is in this sheet?"), "no verb")

expect(AnswerText.isMachineLine("PLAN {}") && AnswerText.isMachineLine("  PASTE {}") && !AnswerText.isMachineLine("Plan your day"), "machine lines")
```

  In "ScreenRouterVia": `needsScreen(question: "fill this sheet with a budget", via: "gemini", ask: { _ in fatalError() })` returns needed `true`, label `"do-request"`. In "SentenceSplitter" (existing suite in TTSChecks): a reply ending `PLAN {...}` / `PASTE {...}` never yields that line.
- [ ] **Step 2: Run** `swift run PipChecks` — expect compile failures.
- [ ] **Step 3: Implement** the types, parsers, prompts, intent check, router line, `isMachineLine`, and switch `SentenceSplitter` and `AppDelegate.visibleText` to it (the splitter's "could still become" rule covers all three prefixes).
- [ ] **Step 4: Run** `swift run PipChecks` — expect `0 failed` (all earlier checks still pass).
- [ ] **Step 5: Commit** `git commit -m "Control: plan/action parsing, prompts, do-request routing"` (add the files above).

---

### Task 3: Safety rules and run limits

**Files:**
- Create: `Sources/PipCore/Control/ControlRules.swift`
- Test: `Sources/PipChecks/ControlChecks.swift` (suite "ControlRun")

**Interfaces:**
- Consumes: `ControlAction`, `KeyCombo` (Task 2).
- Produces:
  - `public enum ControlRules { static let riskyShortcuts: Set<KeyCombo>; static let riskyWords: [String]; static func isRiskyLabel(_ s: String) -> Bool }`
  - `public struct ControlFacts: Sendable { public var frontmostIsTarget: Bool; public var focusedIsSecure: Bool; public var labelAtClick: String? }`
  - `public enum ControlDecision: Equatable, Sendable { case perform, askUser(String), stop(String), finish(String) }`
  - `public struct ControlRun: Sendable { public static let maxActions = 25; public private(set) var performed: Int; public private(set) var isStopped: Bool; public func check(_ a: ControlAction, facts: ControlFacts) -> ControlDecision; public mutating func recordPerformed(_ a: ControlAction); public mutating func stop() }`

Values:
- `riskyShortcuts`: cmd+q, cmd+w, cmd+option+w, cmd+shift+w, cmd+delete, cmd+shift+delete, cmd+option+escape, cmd+shift+q, cmd+option+shift+q, ctrl+cmd+q, cmd+return.
- `riskyWords` (case-insensitive; whole-word match for Latin words, substring for CJK): send, delete, remove, submit, buy, pay, purchase, order, checkout, post, publish, share, sign out, log out, trash, discard; kirim, hapus, beli, bayar, pesan, bagikan, terbitkan, keluar; 送信, 削除, 購入, 共有.
- `check` order: stopped → `.stop("stopped")`; `done` → `.finish(summary)`; `ask` → `.askUser(reason)`; not frontmost target → `.askUser("Another app is in front.")`; `type`/`paste` into secure field → `.stop("That's a password field. Please type it yourself.")`; risky shortcut → `.askUser("This shortcut can close or delete things: <combo>")`; click with risky label → `.askUser("This looks like a \"<label>\" button.")`; `performed >= 25` → `.stop("I reached 25 actions and stopped.")`; same action as the last two performed → `.askUser("I'm repeating the same step.")`; else `.perform`. Pip calls `recordPerformed` after performing (also after the user approved an `askUser`).

- [ ] **Step 1: Write failing checks:**

```swift
let ok = ControlFacts(frontmostIsTarget: true, focusedIsSecure: false, labelAtClick: nil)
var run = ControlRun()
let bold = ControlAction.keys(KeyCombo.parse("cmd+b")!)
expectEqual(run.check(bold, facts: ok), .perform, "plain shortcut")
expectEqual(run.check(.keys(KeyCombo.parse("cmd+q")!), facts: ok), .askUser("This shortcut can close or delete things: cmd+q"), "risky shortcut")
expectEqual(run.check(.type("x"), facts: ControlFacts(frontmostIsTarget: true, focusedIsSecure: true, labelAtClick: nil)), .stop("That's a password field. Please type it yourself."), "password field")
expectEqual(run.check(.click(1, 1), facts: ControlFacts(frontmostIsTarget: true, focusedIsSecure: false, labelAtClick: "Send")), .askUser("This looks like a \"Send\" button."), "risky label")
expectEqual(run.check(.click(1, 1), facts: ControlFacts(frontmostIsTarget: true, focusedIsSecure: false, labelAtClick: "Sender name")), .perform, "whole words only")
expect(ControlRules.isRiskyLabel("Hapus baris") && ControlRules.isRiskyLabel("送信する") && !ControlRules.isRiskyLabel("Bold"), "languages")
expectEqual(run.check(bold, facts: ControlFacts(frontmostIsTarget: false, focusedIsSecure: false, labelAtClick: nil)), .askUser("Another app is in front."), "other app")
run.recordPerformed(bold); run.recordPerformed(bold)
expectEqual(run.check(bold, facts: ok), .askUser("I'm repeating the same step."), "third repeat")
var full = ControlRun(); for i in 0..<25 { full.recordPerformed(.type("\(i)")) }
expectEqual(full.check(.type("z"), facts: ok), .stop("I reached 25 actions and stopped."), "cap")
var stopped = ControlRun(); stopped.stop()
expectEqual(stopped.check(.done("x"), facts: ok), .stop("stopped"), "stop wins over everything")
expectEqual(ControlRun().check(.done("Made the table."), facts: ok), .finish("Made the table."), "done")
```

- [ ] **Step 2: Run** `swift run PipChecks` — expect compile failure.
- [ ] **Step 3: Implement `ControlRules` and `ControlRun`.** `KeyCombo` needs a `description` like `cmd+q` (modifiers in order cmd, ctrl, option, shift) for the message.
- [ ] **Step 4: Run** `swift run PipChecks` — expect `0 failed`.
- [ ] **Step 5: Commit** `git commit -m "Control: safety rules and run limits"`.

---

### Task 4: Performing actions, the stop watcher, Accessibility

**Files:**
- Create: `Sources/PipEngine/Control/MacController.swift`, `Sources/PipEngine/Control/StopWatcher.swift`
- Modify: `Sources/PipEngine/Permissions/Permissions.swift`, `Sources/PipEngine/Capture/ScreenCapturer.swift`, `Sources/Pip/AppDelegate.swift` (launch flag `--control-probe`)
- Test: `Sources/PipChecks/ControlChecks.swift` (suites "KeyCodes", "Pasteboard")

**Interfaces:**
- Consumes: `KeyCombo`, `ScrollDirection`, `TypingChunk`, `ControlText` (Task 2).
- Produces (PipEngine):
  - `Permissions.accessibilityGranted() -> Bool` (`AXIsProcessTrusted`), `Permissions.requestAccessibility()` (`AXIsProcessTrustedWithOptions` with prompt), `Permissions.accessibilitySettingsURL` = `x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility`.
  - `@MainActor public final class MacController`:
    - `public static let eventMarker: Int64 = 0x5049_5043` ('PIPC'), written to `.eventSourceUserData` on every posted event; events posted to `.cghidEventTap`.
    - `public static func keyCode(for key: String) -> CGKeyCode?` (Carbon `kVK_*` constants for every `KeyCombo.allowedKeys` name).
    - `press(_ c: KeyCombo)`, `type(_ text: String)` (walks `ControlText.typingChunks`; text via `keyboardSetUnicodeString` in pieces of ≤ 20 UTF-16 units, 10 ms between events), `paste(_ text: String) async` (snapshot → set string → cmd+v → 500 ms → restore), `click(at: CGPoint)` (mouseMoved, leftMouseDown, leftMouseUp), `scroll(_ d: ScrollDirection, _ amount: Int)` (line units).
    - `focusedElementIsSecure() -> Bool`, `label(at: CGPoint) -> String?` (element at position: title, description, help, and string value ≤ 100 chars, joined; if empty, up to 2 parents), `frontWindowCenter(pid: pid_t) -> CGPoint?` (`CGWindowListCopyWindowInfo`, on-screen, layer 0, first window of that pid).
    - `public static func snapshot(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]]` and `public static func restore(_ items: [[NSPasteboard.PasteboardType: Data]], to pb: NSPasteboard)`.
  - `@MainActor public final class StopWatcher { public func start(onStop: @escaping (String) -> Void) -> Bool; public func stop() }` — `NSEvent.addGlobalMonitorForEvents` for `.keyDown`, `.leftMouseDown`, `.rightMouseDown` plus a local monitor for the same; events whose `cgEvent` carries `eventMarker` are ignored; Esc (key code 53) → `"esc"`, other keys → `"user-key"`, clicks → `"user-click"`; returns false if Accessibility is not granted or a monitor is nil; fires `onStop` at most once per start.
  - `ScreenCapturer.captureDisplay(containing point: CGPoint, excludingBundleID: String, debugDir: URL?) async throws -> Screenshot` — the existing function becomes a call to this with the cursor location.

- [ ] **Step 1: Write failing checks:**

```swift
for k in KeyCombo.allowedKeys { expect(MacController.keyCode(for: k) != nil, "key code for \(k)") }
expect(MacController.keyCode(for: "escape") == 53, "esc is 53")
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
```

  (These run on the main thread: PipChecks' top level is main; mark the suite `MainActor.assumeIsolated` if the compiler requires it.)
- [ ] **Step 2: Run** `swift run PipChecks` — expect compile failure.
- [ ] **Step 3: Implement** Permissions additions, `MacController`, `StopWatcher`, `captureDisplay(containing:)`.
- [ ] **Step 4: Run** `swift run PipChecks` — expect `0 failed`.
- [ ] **Step 5: Add `--control-probe`** (posts nothing): logs `probe accessibility=<bool>`; if granted, starts a `StopWatcher` and for 30 s logs every stop reason it gets (restarting it after each), and every 3 s logs `probe secure=<bool> label=<len>` for the element under the mouse (label length only); then quits.
- [ ] **Step 6: Build** `./scripts/build-app.sh`.
- [ ] **Step 7: Probe with the user (controller):** ask the user to grant Accessibility to Pip if needed (they do it in System Settings), run `open -n build/Pip.app --args --control-probe`, ask them to press Esc once, click once, and click into a password field (e.g. a login page's field) once. PASS when the log shows `esc`, `user-click` and `secure=true`; mark FAILED with the cause otherwise. This confirms Esc is seen with Accessibility alone.
- [ ] **Step 8: Commit** `git commit -m "Control: event posting, clipboard snapshot, stop watcher, Accessibility"`.

---

### Task 5: Approval panel and the working bubble

**Files:**
- Create: `Sources/Pip/Overlay/ApprovalPanel.swift`
- Modify: `Sources/Pip/Overlay/OverlayController.swift` (new phase), `Sources/Pip/AppDelegate.swift` (`--panel-demo <path>`)

**Interfaces:**
- Produces:
  - `@MainActor final class ApprovalPanelController { func show(title: String, lines: [String], note: String, timeout: TimeInterval = 60, completion: @escaping (Bool) -> Void); func close(); var isShowing: Bool { get } }` — `completion(true)` only from **Do it**; Cancel, timeout or `close()` → `completion(false)`, called exactly once.
  - `BubblePhase.working(step: Int, total: Int, label: String)` → shows `Step 3 of 5 · <label> · Esc to stop` with a `gearshape` icon; not click-sensitive, follows the cursor like the other phases.

Panel: `NSPanel` with `.nonactivatingPanel` + `.borderless`, `isFloatingPanel`, level `.floating`, `becomesKeyOnlyIfNeeded = true`, `hidesOnDeactivate = false`, placed near the cursor on the cursor's screen and kept inside its visible frame. SwiftUI content per the Global Constraints style: body `Color(red: 0.98, green: 0.79, blue: 0.20)`, `RoundedRectangle(cornerRadius: 18)` with a 4 pt black stroke, title semibold 15 pt black, numbered lines 14 pt black, note 12 pt black at 70% opacity, two black `Capsule` buttons with yellow 14 pt semibold text, no `.keyboardShortcut`, width 380, `crown.fill` SF Symbol in gold `Color(red: 0.96, green: 0.72, blue: 0.10)` about 26 pt, rotated −15°, sitting on the top-left corner.

- [ ] **Step 1: Implement `ApprovalPanelController` and the view.**
- [ ] **Step 2: Add `BubblePhase.working`** to the bubble's icon and text switches.
- [ ] **Step 3: Add `--panel-demo <path>`:** renders the panel view with a sample plan (`Monthly budget template`, 4 steps) through `ImageRenderer` at scale 2 to the given PNG path, then shows the real panel for 15 s and logs `panel-demo result=<bool>`, then quits.
- [ ] **Step 4: Build and run checks:** `./scripts/build-app.sh` and `swift run PipChecks` (`0 failed`).
- [ ] **Step 5: Look at it (controller):** run `open -n build/Pip.app --args --panel-demo <scratchpad>/panel.png`, open the PNG, compare against `docs/superpowers/specs/2026-12-13-chat-box-style.png` for colours, outline, buttons and crown. Fix until it matches the style rules.
- [ ] **Step 6: Commit** `git commit -m "Control: approval panel in the chat box style, working bubble"`.

---

### Task 6: The control session

**Files:**
- Create: `Sources/Pip/Control/ControlSession.swift`
- Modify: `Sources/Pip/AppDelegate.swift`

**Interfaces:**
- Consumes: everything above; `GeminiClient`, `OverlayController`, `ApprovalPanelController`, `MacController`, `StopWatcher`, `ScreenCapturer.captureDisplay(containing:)`.
- Produces:
  - `@MainActor final class ControlSession { init(plan: ControlPlan, languageName: String, target: NSRunningApplication, gemini: GeminiClient, controller: MacController, watcher: StopWatcher, overlay: OverlayController, panel: ApprovalPanelController, bundleID: String, debugDir: @escaping () -> URL?, speak: @escaping (String) -> Void, onEnd: @escaping (String) -> Void); func start(); func stop(_ reason: String); var isRunning: Bool { get } }`
  - `static let settle: Duration = .milliseconds(700)`, `static let requestTimeout: Duration = .seconds(30)`, `static let quotaWait: Duration = .seconds(15)`.

Session behaviour (spec sections 2–4 and the calls after the builder check):
- `start()`: `watcher.start { reason in self.stop(reason) }` — false → `onEnd("I can't watch for the stop key, so I won't start.")`. Activate `target`. Find the display: `controller.frontWindowCenter(pid: target.processIdentifier)` or the cursor location; keep it for the run. Then loop.
- Each turn: show `.working(step: run.performed + 1, total: plan.steps.count, label: <the plan step at min(performed, last)>)`; capture; build `ControlPrompt.messages`; collect the whole Gemini reply (stream joined, `requestTimeout`); on `.quota` show "Waiting for Gemini's free limit…", wait `quotaWait`, retry once; parse with `ControlProtocol.action` (nil → one retry with the note `Reply with one JSON object only.`, then stop "I couldn't understand the next step."); **after every await, if `run.isStopped` return**; gather `ControlFacts` (`frontmost pid == target pid`, `focusedElementIsSecure()` for type/paste, `label(at:)` for click using `ControlPoint.screenPoint(..., order: ControlPoint.order, displayBounds: shot.displayBounds)`); `run.check`.
  - `.perform`: do it via `MacController`, `run.recordPerformed`, log `control action #<n> <logDescription>` (click logs the screen point), sleep `settle`.
  - `.askUser(reason)`: stop watcher, `panel.show(title: "Pip needs your OK", lines: [reason], note: "Do it continues. Cancel stops.")`; on Do it: restart watcher, re-activate target; if the reason came from a model `ask`, set `approvedReason` for the next request; otherwise perform that pending action and `recordPerformed`; continue. Cancel → stop("cancelled").
  - `.stop(msg)`: end with msg. `.finish(summary)`: end with summary.
- `stop(reason)`: `run.stop()`, cancel the loop task, `watcher.stop()`, `panel.close()`, `onEnd(<message>)` once — messages: esc/user-key/user-click/hotkey → "Stopped."; cancelled → "Cancelled."; Gemini errors → "Gemini didn't answer, so I stopped after <n> actions."
- Logs: `control start steps=<n>`, `control action #...`, `control stop reason=<r> actions=<n>`, `control done actions=<n>`. Never typed text.

AppDelegate wiring:
- `hotkeyDown`: remember `questionTarget = NSWorkspace.shared.frontmostApplication` (when it isn't Pip). If a session is running: `session.stop("hotkey")` and return without recording. If the approval panel is showing: close it (cancels the plan) and continue as usual.
- `answer(_:)`: pass `canAct: online && shot != nil` to `PromptBuilder.messages`; `StreamedAnswer` gains `hadScreenshot`.
- `finishAnswer`: when `streamed.isOnline && streamed.hadScreenshot`, `ControlProtocol.plan(fromReply: streamed.reply)` gives a plan, and `questionTarget` is set: speak the steps (numbered, `AnswerText.spoken`), show the panel (title = goal, lines = numbered steps, note = `Pip will look at your screen and type/click for you. Esc stops it.`). On Do it: if `!Permissions.accessibilityGranted()` → `requestAccessibility()`, open the settings URL, show "Allow Pip in System Settings → Privacy & Security → Accessibility, then click Do it." and show the same panel again; else if `chooseBrain() != .online` → message "Pip needs the internet to do this." ; else start a `ControlSession`. `onEnd` shows the message (8 s), speaks it, and records `history.record(user: heard, assistant: "I did this on your screen: <message>")`.
- Turning Allow Internet off stops a running session (`stop("internet off")`).

- [ ] **Step 1: Implement `ControlSession`.**
- [ ] **Step 2: Wire `AppDelegate`.**
- [ ] **Step 3: Build and check:** `./scripts/build-app.sh`; `swift run PipChecks` → `0 failed`.
- [ ] **Step 4: Smoke run (controller, with the user present and told first):** the user opens a new blank Google Sheet, holds the hotkey and asks "make a 3-column shopping list header in this sheet". Expect: plan panel → Do it → actions in the log → summary spoken. Then the same again pressing Esc after the first action: log shows `control stop reason=esc` and no later `control action`. Record PASS/FAILED with causes in the ledger.
- [ ] **Step 5: Commit** `git commit -m "Control: plan approval and the step loop"`.

---

### Task 7: Offline paste shortcut

**Files:**
- Modify: `Sources/Pip/AppDelegate.swift`

**Interfaces:**
- Consumes: `ActionIntent.looksLikeDoRequest`, `ControlProtocol.paste(fromReply:)`, `PromptBuilder` `canPaste`, `ApprovalPanelController`, `MacController.paste`, Accessibility helpers.

- [ ] **Step 1: Pass `canPaste: !online && ActionIntent.looksLikeDoRequest(t.text)`** when building local messages (online answers never get it).
- [ ] **Step 2: In `finishAnswer`,** for a local answer with a `PASTE` text and a `questionTarget`: show the panel — title `Paste this into <target app name>?`, lines = the first 5 rows of the text with tabs shown as ` | ` (plus `… and <k> more rows` when longer), note `Pip will paste into the selected cell or field.` On Do it: Accessibility check as in Task 6; activate the target, wait 300 ms, `MacController.paste(text)`, show "Pasted." Log `paste rows=<n> len=<chars>` only.
- [ ] **Step 3: Build and check:** `./scripts/build-app.sh`; `swift run PipChecks` → `0 failed`.
- [ ] **Step 4: Commit** `git commit -m "Control: offline paste shortcut"`.

---

### Task 8: Verification with the user, docs

**Files:**
- Modify: `PLAN.md` (ToolExecutor row: built, how it's guarded; Accessibility row), `README.md` (how to use "do it" requests, the panel, Esc, Accessibility, privacy: one screenshot per step goes to Google)

- [ ] **Step 1: Run the scenarios with the user** (they drive the keys and their own Sheet; Claude reads the log). Each is PASS or FAILED with the cause:
  1. Online, blank Sheet: "make a monthly budget template in this sheet" → plan, Do it, finished template, summary spoken.
  2. Esc during a run → stops; no action after the Esc in the log.
  3. A click of the user's own during a run → stops.
  4. Cancel on the plan panel → nothing happens.
  5. "share this sheet with my friend" → the run asks before the Share step (risky label or model ask).
  6. Copy an image before scenario 1; after it, paste in Preview/Notes → the image is still on the clipboard.
  7. Allow Internet off: "put a table of the days of the week in this sheet" → paste panel, Do it, table pasted.
  8. A plain question online ("what's 12 times 7?") still answers normally with no plan.
- [ ] **Step 2: Update `PLAN.md` and `README.md`** with what was built and the measured numbers (gate hits, steps per scenario, time per step).
- [ ] **Step 3: Commit** `git commit -m "Control: docs and verification results"`.
- [ ] **Step 4:** Whole-branch review (most capable model) per subagent-driven-development, then finishing-a-development-branch — no merge or push without the user's OK.
