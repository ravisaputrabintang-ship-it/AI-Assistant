# Pip controls the Mac: one yes per plan, keyboard first

Date: 2026-12-13. Project 3 of the agreed list ("control my Mac"), moved forward by the user. It builds on
the `online-brain` branch (Gemini when online, local model when offline), which is not merged yet.

## Intent

The user builds Google Sheets templates. Today Pip can explain what to type but "can't put it in by
itself". The user wants a "take control of my Mac" mode like Claude's: Pip does the work on screen
while the user watches. Sheets is the first case; it should also work in other apps.

## User decisions (as decided in conversation)

- **One yes per plan.** Pip shows its plan; the user approves once; Pip then carries out the whole plan
  without asking before each step. (Chosen over "a yes before each click and each piece of typing".)
- **Online only.** Step-by-step control works only when Pip's brain is online (Gemini). Offline, Pip
  is limited to the paste shortcut: the local model writes the table, Pip pastes it after a yes.
- **Keyboard first (approach C).** Pip prefers typing, shortcuts and pasting; it clicks by screen
  position only when no key does the job.
- Still $0, Gemini free tier only. The user already accepted that the free tier lets Google use the
  content it is sent; here that means one screenshot per step.

## Goals

- The user asks, by voice as today, for something done on screen ("make a monthly budget template in
  this sheet"). Pip answers with a short numbered plan, shown in a panel and spoken.
- The user approves with one click on **Do it** (or cancels). Pip then works through the plan in the
  app that was in front when the question was asked, looking at the screen before every step.
- The user can stop it at any moment, and always sees which step it is on.
- Pip stops and asks again for anything outside the approved plan or anything risky (below).
- At the end Pip says briefly what it did (spoken + bubble).

## Non-goals

- Control while offline (only the paste shortcut works offline).
- Running in the background or on a schedule; acting with no question from the user.
- Reading the app's button list through Accessibility to pick targets (approach B). Possible later
  for normal Mac apps if position clicks turn out unreliable there.
- Drag and drop, right-click menus, file pickers, multiple windows at once.
- Google Docs or CapCut specifics (projects 4 and 5).

## Anti-goals (a failure even if it works)

- Any action before the user clicks **Do it**.
- Typing a password, or typing into a password field.
- Sending, deleting, submitting, buying, paying, posting or publishing without a fresh yes.
- Continuing after the user pressed Esc, pressed Pip's hotkey, or clicked/typed themselves.
- Leaving the user's clipboard replaced by Pip's paste.
- Typed text or screenshots written to the log or to disk outside debug mode.
- Any cost.

## Constraints

- Swift + AppKit/SwiftUI, SwiftPM with Command Line Tools, no new dependencies. Uses ApplicationServices
  (Accessibility: `AXIsProcessTrustedWithOptions`, `AXUIElementCopyElementAtPosition`), CoreGraphics
  (`CGEvent` keyboard/mouse events, a listen-only `CGEventTap` for the stop keys), AppKit (`NSPasteboard`,
  `NSWorkspace`, `NSRunningApplication`).
- Logic that can be tested without the screen goes in PipCore with checks in PipChecks.
- Gemini: same client, model and key handling as the online brain. The key is never logged.
- Accessibility permission is asked the first time the user clicks **Do it**, never at launch.
- Screenshots: same capture as today (downscaled, in memory, saved only in debug mode).
- Before relying on Gemini's click positions, measure them (see "First task").

## Approaches considered

- **A. Screenshot only:** Gemini answers with a screen position for every action. Works in any app,
  but every action is a click that can land slightly off; most requests per task.
- **B. Accessibility element list only:** precise in native apps; nearly blind in Google Sheets,
  whose grid is drawn as a picture, so cells are not in the list.
- **C. Keyboard first, screenshot positions for the rest (chosen by the user):** fewest clicks,
  fewest misses, fewest requests; Sheets is very keyboard-friendly.

## How it works

### 1. Recognising a "do it" request and making the plan

Online answers get one more instruction in the system prompt: when the user asks Pip to *do* something
on their screen (not to explain it), reply with one short sentence plus a final line
`PLAN {"goal":"…","steps":["…","…"]}` (3–10 plain-language steps, in the user's language). Like the
`POINT` line today, the `PLAN` line is never shown as text or spoken; Pip parses it. Questions keep
working exactly as before. If the brain is local, the instruction is not given (see section 6).

A plan is only offered when a screenshot was taken for this question (the screen router already decides
that); a plan made without seeing the screen is not offered.

### 2. Approval panel

A small panel near the cursor lists the goal and numbered steps, with **Do it** and **Cancel**
buttons and the line "Pip will look at your screen and type/click for you. Esc stops it." There is
no default button: Return does nothing, so a stray keypress cannot approve. Pip speaks the plan.
Holding Pip's hotkey to ask something else, or 60 s without an answer, cancels the plan.

Clicking a button makes Pip the active app. Pip remembers the app that was in front when the question
was asked (the *target app*) and brings it back to the front before the first step.

First **Do it** without the Accessibility permission: Pip asks for it (system prompt + a message with
the System Settings path) and does not start; the user clicks **Do it** again after granting it.

### 3. The step loop

For each step, until done or stopped:
1. Screenshot of the display the target app's front window is on (fixed for the run).
2. Send Gemini: the goal, the approved steps, a list of actions done so far with their results, and
   the screenshot. System prompt asks for exactly one JSON object naming the next action:
   - `{"action":"keys","keys":"cmd+b"}`: one key or shortcut (modifiers cmd, shift, option, ctrl).
   - `{"action":"type","text":"…"}`: type text into the focused field.
   - `{"action":"paste","text":"…"}`: put text on the clipboard and press ⌘V; for tables, tab-separated
     columns and newline-separated rows (Sheets turns this into cells).
   - `{"action":"click","point_2d":[x,y]}`: 0–1000 coordinates of the screenshot, as `POINT` uses.
   - `{"action":"scroll","direction":"down","amount":3}`.
   - `{"action":"done","summary":"…"}`.
   - `{"action":"ask","reason":"…"}`: the next action is outside the plan or risky.
   The prompt says to prefer keys/type/paste and use click only when no key works.
3. Pip checks the action against the safety rules (section 4), then performs it.
4. Wait for the screen to settle (short fixed delay, about 0.7 s; the builder may tune it), then loop.

Limits: at most 25 actions per plan; if the same action is chosen 3 times in a row, stop and ask. Any
Gemini error (quota, timeout, network, Allow Internet switched off) stops the run with a message saying
how far it got. There is no fallback to the local model during a run.

Bubble during the run: `Step 3 of 5 · Making row 1 bold · Esc to stop`. Pip does not speak each step;
it speaks only the plan, any question, and the final summary.

### 4. Safety rules enforced in Pip's code (not only by asking the model)

- **Stop:** a listen-only event tap watches for Esc, Pip's hotkey, and any key press or mouse click
  that did not come from Pip (Pip marks its own events, e.g. via the event's user-data field). Any of
  these stops the run immediately, before the next action. The tap exists only while a run is active.
- **Target app only:** before every action, if the frontmost app is not the target app, stop and ask.
- **Password fields:** before `type` or `paste`, if the focused element is a secure text field
  (`AXSecureTextField` subrole), stop and hand control back to the user.
- **Risky clicks:** before `click`, Pip reads the element at that point through Accessibility; if its
  title/label/description contains a risky word (send, delete, remove, submit, buy, pay, purchase,
  order, post, publish, share, sign out, and the same words in the user's language when known), stop
  and ask. Where web content exposes nothing, this check passes silently; the model's own `ask` and
  the stop keys remain.
- **Risky keys:** shortcuts that quit, close or delete (⌘Q, ⌘W, ⌘⌫, ⌘⇧⌫, ⌥⌘Esc and similar) need a
  fresh yes.
- **Ask again** = the approval panel reappears with the reason and the single proposed action; Do it
  performs that one action and continues the plan; Cancel ends the run.
- **Clipboard:** before a paste Pip saves the clipboard's current contents and restores them after the
  paste has landed.
- **Logs:** action kind, step number, coordinates and text *length* only, never the typed text.

### 5. Coordinates

`point_2d` (0–1000 of the screenshot) maps to global screen points through the screenshot's display
bounds (top-left origin, as `Screenshot.displayBounds` already stores), which is also the coordinate
space of `CGEvent` mouse events. This handles Retina scaling and a second display. The mapping is a
pure function with checks.

### 6. Offline: the paste shortcut

When the brain is local and the user asks Pip to put something in (a table, a list), the local model's
answer can end with `PASTE {"text":"…"}`. Pip then shows the same approval panel with one step
("Paste this into the selected cell") and a preview of the first rows. Do it brings the target app
back and pastes (clipboard saved and restored). No screenshots in the loop, no other actions.

## First task (a gate)

Measure Gemini Flash-Lite's click accuracy before building the loop. A self-test inside Pip (like the
existing Gemini self-test, run from a launch flag) draws a synthetic test image in code: a spreadsheet-
like grid with column letters and row numbers, plus a few labelled buttons and a menu bar, at the
screenshot size Pip really sends. It asks Gemini for the `point_2d` of about 10 named targets and logs,
for each, whether the point fell inside the target and the distance from its centre. No real screen
content is sent. If most targets are missed, stop and bring the result to the user before going on.

## Calls made after the builder check (Claude's calls, not the user's)

- **Stop watcher without a second permission.** Use AppKit global monitors (`NSEvent.addGlobalMonitorForEvents`)
  for key-down and mouse-down instead of a `CGEventTap`: Apple documents that key monitoring needs only
  Accessibility trust, which the run needs anyway, so no Input Monitoring prompt. Pip's own posted events
  carry a marker in `eventSourceUserData`, read back through `NSEvent.cgEvent`, so they don't count as
  "the user acted". The plan's first task includes a tiny test that confirms Esc is seen with Accessibility
  alone. If the watcher cannot be installed, the run does not start (the stop keys are an anti-goal).
- **Esc reaches the app too.** A monitor only listens, so Esc also goes to the target app (in Sheets it
  cancels a cell edit). Acceptable: the user pressed it to stop.
- **Hotkey during a run** stops the run only; it does not start a recording. The next press works as usual.
- **After a model `ask`:** the panel shows the model's reason. Do it continues the loop with a note to
  Gemini that the user approved that reason; the action Gemini then picks runs without another panel,
  unless Pip's own checks (section 4) trip. Cancel ends the run.
- **Screen router:** "do it for me" requests ("put", "fill", "make … in this sheet", "type", "add") count as
  needing the screen, so they get a screenshot and can get a plan.
- **Free-tier limit:** on a rate-limit error (HTTP 429 / RESOURCE_EXHAUSTED) Pip waits 15 s, shows
  "Waiting for Gemini's free limit…", and retries once; a second failure stops the run with how far it got.
- **Branch:** work branches from `online-brain` and merges after it.
- **Gate threshold:** continue if at least 8 of 10 targets are hit (point inside the target); otherwise
  stop and report to the user.
- **Panel look (user's decision, 12/13: "Yes, use it"):** the approval panel uses the style of the
  user's chat box picture, saved as `2026-12-13-chat-box-style.png` next to this doc: warm yellow
  body with a thick black outline and rounded corners, black pill buttons with yellow text (**Do it**,
  **Cancel**), and the small gold crown on the top-left corner. The painted texture is not required;
  flat colours drawn in SwiftUI are fine. The hand-painted look in the picture is an illustration, not
  an image to embed.

## Left to the builder

File layout, names, exact prompt wording, the settle delay, how the panel looks (consistent with the
existing bubble), and the exact list of risky shortcuts, within the rules above.
