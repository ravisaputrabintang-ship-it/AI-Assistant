# Pip Online Brain Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** When Allow Internet is on, a Gemini key is saved and the network is up, Pip answers with Google's Gemini (free tier, screenshot only when needed); otherwise, or on any Gemini failure, it answers with the local Ollama model as today.

**Architecture:** Pure decision logic in PipCore (host allowlist, brain choice with back-off, Gemini request encoding and SSE parsing), I/O in PipEngine (Keychain key store, `GeminiClient` over URLSession), wiring in the Pip app (menu, key window, network monitor, answer path with first-text timeout and fallback). Speech-to-text, speech output, screen router, history, loop guard are reused unchanged.

**Tech Stack:** Swift 6 / SwiftPM (Command Line Tools), AppKit + SwiftUI, URLSession, Network.framework (`NWPathMonitor`), Security.framework (Keychain). No new dependencies.

**Spec:** `docs/superpowers/specs/2026-12-12-online-brain-design.md`

## Global Constraints

- $0: free tier only; Pip never creates or links billing. Key window says to use a key from a project with no billing.
- Network: localhost always; `https://generativelanguage.googleapis.com` only when Allow Internet is on; nothing else, ever. Enforced in code before every request.
- The API key lives only in the Keychain (service `local.pip.Pip.gemini`) and the `x-goog-api-key` header. Never in URLs, logs, debug files, UserDefaults or the repo. The user pastes it themselves; no terminal step.
- Audio never leaves the Mac. Screenshots are sent only when the screen router says yes, never written to disk outside debug mode.
- Gemini field names not yet confirmed by Google's docs (`alt=sse` format, `systemInstruction`, `generationConfig.maxOutputTokens`, thinking field, quota error shape) are confirmed by Task 6 before Task 7 depends on them.
- Gemini answers: output cap 1024 tokens (`GeminiProtocol.outputCap`), first-text timeout 8 s (`BrainChooser.firstTextTimeout`), back-off 900 s after quota errors, 60 s after other errors.
- Checks run with `swift run PipChecks` (exit 0, "N checks, 0 failed"). App built with `scripts/build-app.sh` (signed "Pip Local Signing").
- Commit after each task; messages end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **Wi-Fi drops in the middle of an online answer** → what was already shown/spoken stays, the answer ends, the log says `brain=online interrupted`, no local restart. (Task 7, `fallbackAfterTextDoesNotRestart`)
2. **Key revoked or wrong (HTTP 400/401/403)** → this question answered locally, 60 s back-off, status line says "Gemini key not accepted". (Task 2 `keyRejectedReason`, Task 7)
3. **Gemini returns no text (safety block, empty candidates)** → answered locally as if it had failed. (Task 3 `sseNoTextIsEmpty`, Task 7)
4. **Allow Internet switched off while an online answer streams** → that request is cancelled at once; nothing more is sent. (Task 7, manual step)
5. **Network says "up" but Google is unreachable (captive portal, DNS)** → local answer within the 8 s first-text timeout, 60 s back-off. (Task 2 `timeoutBacksOffOneMinute`, Task 7)

---

### Task 1: Host allowlist

**Files:**
- Modify: `Sources/PipCore/LLM/LocalOnly.swift` (rename type inside to `NetworkPolicy`, keep `LocalOnly` as a thin wrapper)
- Test: `Sources/PipChecks/LLMChecks.swift` (new suite "NetworkPolicy")

**Interfaces:**
- Produces: `NetworkPolicy.geminiHost: String = "generativelanguage.googleapis.com"`; `NetworkPolicy.isAllowed(_ url: URL, internetAllowed: Bool) -> Bool`; `LocalOnly.isAllowed(_:)` == `NetworkPolicy.isAllowed(_, internetAllowed: false)` (existing callers unchanged).

- [ ] **Step 1: Write the failing checks**

```swift
Harness.run("NetworkPolicy") {
    let g = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/x:streamGenerateContent")!
    expect(NetworkPolicy.isAllowed(g, internetAllowed: true), "policyGeminiWhenAllowed")
    expect(!NetworkPolicy.isAllowed(g, internetAllowed: false), "policyGeminiBlockedWhenOff")
    expect(!NetworkPolicy.isAllowed(URL(string: "http://generativelanguage.googleapis.com/x")!, internetAllowed: true), "policyGeminiNeedsHTTPS")
    expect(!NetworkPolicy.isAllowed(URL(string: "https://evil.example.com/x")!, internetAllowed: true), "policyOtherHostBlocked")
    expect(!NetworkPolicy.isAllowed(URL(string: "https://generativelanguage.googleapis.com.evil.com/x")!, internetAllowed: true), "policyLookalikeBlocked")
    expect(NetworkPolicy.isAllowed(URL(string: "http://127.0.0.1:11434/api/chat")!, internetAllowed: false), "policyLocalhostAlways")
    expect(!LocalOnly.isAllowed(g), "localOnlyStillBlocksGemini")
}
```
Register nothing new (it runs inside `LLMChecks.run()`).

- [ ] **Step 2: Run, expect a compile error** — `swift run PipChecks` → "cannot find 'NetworkPolicy'".
- [ ] **Step 3: Implement `NetworkPolicy`** — exact host match, scheme `https` for the Gemini host, existing localhost rule unchanged.
- [ ] **Step 4: Run** — `swift run PipChecks` → `0 failed`.
- [ ] **Step 5: Commit** — `git commit -m "Network allowlist: Gemini host only when Allow Internet is on"`.

### Task 2: Brain choice and back-off

**Files:**
- Create: `Sources/PipCore/LLM/BrainChooser.swift`
- Test: `Sources/PipChecks/BrainChecks.swift` (new `BrainChecks.run()`, registered in `Sources/PipChecks/main.swift` after `RepetitionChecks.run()`)

**Interfaces:**
- Produces:
  - `enum Brain: Equatable, Sendable { case online; case local(reason: String) }` — reasons: `"internet-off"`, `"no-key"`, `"offline"`, `"backoff"`.
  - `enum GeminiFailure: Equatable, Sendable { case quota; case keyRejected; case timeout; case noText; case other(String) }` with `var logReason: String` (`"http-429"`, `"key-rejected"`, `"timeout"`, `"no-text"`, `"error:<x>"`).
  - `struct BrainChooser: Sendable` with `static let firstTextTimeout: TimeInterval = 8`, `static let quotaBackoff: TimeInterval = 900`, `static let otherBackoff: TimeInterval = 60`; `func choose(internetAllowed: Bool, hasKey: Bool, networkUp: Bool, now: Date) -> Brain`; `mutating func recordFailure(_ f: GeminiFailure, at: Date)`; `mutating func recordSuccess()`; `var lastFailure: GeminiFailure?`.
  - `GeminiFailure.from(httpStatus: Int, errorStatus: String?) -> GeminiFailure` (429 or `RESOURCE_EXHAUSTED` → `.quota`; 400 with `API_KEY_INVALID`/401/403 → `.keyRejected`; else `.other("http-\(code)")`).
  - `enum GeminiError: Error, Equatable, Sendable { case blocked; case noKey; case failure(GeminiFailure) }` (in PipCore so the app's fallback rule in Task 7 can see it; thrown by `GeminiClient` in Task 4).

- [ ] **Step 1: Write the failing checks**

```swift
let t0 = Date(timeIntervalSince1970: 1_000_000)
var c = BrainChooser()
expectEqual(c.choose(internetAllowed: false, hasKey: true, networkUp: true, now: t0), .local(reason: "internet-off"), "brainInternetOff")
expectEqual(c.choose(internetAllowed: true, hasKey: false, networkUp: true, now: t0), .local(reason: "no-key"), "brainNoKey")
expectEqual(c.choose(internetAllowed: true, hasKey: true, networkUp: false, now: t0), .local(reason: "offline"), "brainOffline")
expectEqual(c.choose(internetAllowed: true, hasKey: true, networkUp: true, now: t0), .online, "brainOnline")
c.recordFailure(.quota, at: t0)
expectEqual(c.choose(internetAllowed: true, hasKey: true, networkUp: true, now: t0.addingTimeInterval(899)), .local(reason: "backoff"), "quotaBacksOff15Min")
expectEqual(c.choose(internetAllowed: true, hasKey: true, networkUp: true, now: t0.addingTimeInterval(901)), .online, "quotaBackoffEnds")
var d = BrainChooser()
d.recordFailure(.timeout, at: t0)
expectEqual(d.choose(internetAllowed: true, hasKey: true, networkUp: true, now: t0.addingTimeInterval(59)), .local(reason: "backoff"), "timeoutBacksOffOneMinute")
expectEqual(d.choose(internetAllowed: true, hasKey: true, networkUp: true, now: t0.addingTimeInterval(61)), .online, "timeoutBackoffEnds")
expectEqual(GeminiFailure.from(httpStatus: 429, errorStatus: nil), .quota, "failure429")
expectEqual(GeminiFailure.from(httpStatus: 400, errorStatus: "RESOURCE_EXHAUSTED"), .quota, "failureExhausted")
expectEqual(GeminiFailure.from(httpStatus: 403, errorStatus: "PERMISSION_DENIED"), .keyRejected, "keyRejectedReason")
expectEqual(GeminiFailure.from(httpStatus: 500, errorStatus: "INTERNAL"), .other("http-500"), "failureOther")
```

- [ ] **Step 2: Run, expect compile error.**
- [ ] **Step 3: Implement** — `choose` checks in the order internet-off, no-key, offline, backoff; `recordFailure` sets `backoffUntil = at + (f == .quota ? quotaBackoff : otherBackoff)`.
- [ ] **Step 4: Run** — `0 failed`.
- [ ] **Step 5: Commit** — `"Brain choice: online/local with back-off after Gemini failures"`.

### Task 3: Gemini request encoding and stream parsing

**Files:**
- Create: `Sources/PipCore/LLM/GeminiProtocol.swift`
- Test: `Sources/PipChecks/BrainChecks.swift` (suite "GeminiProtocol")

**Interfaces:**
- Consumes: `ChatMessage` (role `system`/`user`/`assistant`, `images` base64 JPEG).
- Produces:
  - `enum GeminiProtocol` with `static let outputCap = 1024`, `static func body(messages: [ChatMessage], thinking: ThinkingSetting?) throws -> Data` (JSON), `static func text(fromEvent json: Data) -> String?` (joins `candidates[0].content.parts[].text`; nil when none), `static func errorStatus(fromBody: Data) -> String?` (reads `error.status`).
  - `struct SSELineBuffer` with `mutating func append(_ data: Data) -> [Data]` returning each complete `data: ` payload (without the prefix), ignoring blank lines and `:` comments.
  - `struct ThinkingSetting: Sendable { var fieldPath: [String]; var value: String }` — encodes `value` at `generationConfig.<fieldPath…>`. Task 6 fills the confirmed path; until then callers pass `nil` and no thinking field is sent.
- Encoding rules: the first `system` message → `systemInstruction.parts[0].text`; `assistant` → role `model`; `user` → role `user`; each image → part `inlineData {mimeType: "image/jpeg", data}` placed before that message's text part; `generationConfig.maxOutputTokens = outputCap`; no temperature.

- [ ] **Step 1: Write the failing checks**

```swift
let msgs = [ChatMessage(role: "system", content: "SYS"),
            ChatMessage(role: "user", content: "q1"), ChatMessage(role: "assistant", content: "a1"),
            ChatMessage(role: "user", content: "q2", images: ["QUJD"])]
let json = try JSONSerialization.jsonObject(with: try GeminiProtocol.body(messages: msgs, thinking: nil)) as! [String: Any]
let sys = (json["systemInstruction"] as! [String: Any])["parts"] as! [[String: Any]]
expectEqual(sys.first?["text"] as? String, "SYS", "geminiSystemInstruction")
let contents = json["contents"] as! [[String: Any]]
expectEqual(contents.map { $0["role"] as! String }, ["user", "model", "user"], "geminiRoles")
let lastParts = contents[2]["parts"] as! [[String: Any]]
expectEqual((lastParts[0]["inlineData"] as? [String: String])?["mimeType"], "image/jpeg", "geminiImageFirst")
expectEqual(lastParts[1]["text"] as? String, "q2", "geminiTextAfterImage")
expectEqual((json["generationConfig"] as! [String: Any])["maxOutputTokens"] as? Int, 1024, "geminiOutputCap")
expect((json["generationConfig"] as! [String: Any])["temperature"] == nil, "geminiNoTemperature")
let withThinking = try JSONSerialization.jsonObject(with: try GeminiProtocol.body(messages: msgs,
    thinking: ThinkingSetting(fieldPath: ["thinkingConfig", "thinkingLevel"], value: "low"))) as! [String: Any]
expectEqual(((withThinking["generationConfig"] as! [String: Any])["thinkingConfig"] as? [String: String])?["thinkingLevel"], "low", "geminiThinkingPath")

var sse = SSELineBuffer()
let lines = sse.append(Data("data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Hel\"}]}}]}\n\n: ping\n\ndata: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"lo\"}]}}]}\n".utf8))
expectEqual(lines.compactMap(GeminiProtocol.text(fromEvent:)), ["Hel", "lo"], "sseTwoEvents")
expectEqual(GeminiProtocol.text(fromEvent: Data("{\"candidates\":[{\"finishReason\":\"SAFETY\"}]}".utf8)), nil, "sseNoTextIsEmpty")
expectEqual(GeminiProtocol.errorStatus(fromBody: Data("{\"error\":{\"code\":429,\"status\":\"RESOURCE_EXHAUSTED\"}}".utf8)), "RESOURCE_EXHAUSTED", "geminiErrorStatus")
var split = SSELineBuffer()
expectEqual(split.append(Data("data: {\"a\"".utf8)).count, 0, "sseWaitsForLineEnd")
expectEqual(split.append(Data(":1}\n".utf8)).count, 1, "sseJoinsSplitLine")
```

- [ ] **Step 2: Run, expect compile error.**
- [ ] **Step 3: Implement** with `JSONSerialization` (dictionary building keeps the field names in one place for Task 6 to adjust).
- [ ] **Step 4: Run** — `0 failed`.
- [ ] **Step 5: Commit** — `"Gemini request encoding and SSE parsing (field names to be confirmed)"`.

### Task 4: Key store and Gemini client

**Files:**
- Create: `Sources/PipEngine/LLM/GeminiKeyStore.swift`, `Sources/PipEngine/LLM/GeminiClient.swift`
- Test: `Sources/PipChecks/BrainChecks.swift` (suite "GeminiClient"); PipChecks already depends on PipEngine — confirm in `Package.swift`, add the dependency if missing.

**Interfaces:**
- Consumes: `NetworkPolicy`, `GeminiProtocol`, `SSELineBuffer`, `GeminiFailure.from`, `GeminiError`.
- Produces:
  - `struct GeminiKeyStore { init(service: String = "local.pip.Pip.gemini"); func load() -> String?; func save(_ key: String) throws; func remove() throws; var hasKey: Bool }` (Keychain generic password, account `"api-key"`).
  - `final class GeminiClient: @unchecked Sendable { init(model: String, key: @escaping @Sendable () -> String?, internetAllowed: @escaping @Sendable () -> Bool, session: URLSession = .shared); static func makeRequest(model: String, key: String, body: Data) -> URLRequest; func stream(messages: [ChatMessage], thinking: ThinkingSetting?) -> AsyncThrowingStream<String, Error> }`.
  - Throws `GeminiError` (Task 2): HTTP errors map through `GeminiFailure.from(httpStatus:errorStatus:)`; a stream with no text at all finishes with `.failure(.noText)`; URL errors map to `.failure(.other("network:<code>"))`, cancellation to `CancellationError`.
  - URL: `https://generativelanguage.googleapis.com/v1beta/models/<model>:streamGenerateContent?alt=sse`. Redirects to any host refused (URLSession delegate returns nil for redirects).

- [ ] **Step 1: Write the failing checks**

```swift
let r = GeminiClient.makeRequest(model: "gemini-3.8-flash", key: "TESTKEY", body: Data("{}".utf8))
expectEqual(r.url?.host(), NetworkPolicy.geminiHost, "clientHost")
expect(r.url?.absoluteString.contains("TESTKEY") == false, "clientKeyNotInURL")
expectEqual(r.value(forHTTPHeaderField: "x-goog-api-key"), "TESTKEY", "clientKeyHeader")
expectEqual(r.httpMethod, "POST", "clientPost")
expect(r.url?.path().hasSuffix(":streamGenerateContent") == true, "clientStreamPath")

// Blocked when internet is off: fails before any request is sent.
let off = GeminiClient(model: "m", key: { "K" }, internetAllowed: { false })
var blocked = false
do { for try await _ in off.stream(messages: [], thinking: nil) {} } catch GeminiError.blocked { blocked = true }
expect(blocked, "clientBlockedWhenOff")

let store = GeminiKeyStore(service: "local.pip.PipChecks.test")
try? store.remove()
expect(!store.hasKey, "keyStoreEmpty")
try store.save("abc123")
expectEqual(store.load(), "abc123", "keyStoreRoundTrip")
try store.remove()
expect(store.load() == nil, "keyStoreRemoved")
```
(The harness's `run` takes a sync closure; for the async check add `Harness.runAsync(_:_:)` that blocks on a `Task` with a semaphore, or run the stream check via a small helper — builder's choice.)

- [ ] **Step 2: Run, expect compile error.**
- [ ] **Step 3: Implement** — streaming like `OllamaClient.chat` (bytes → `SSELineBuffer` → `GeminiProtocol.text`), non-200 bodies read fully for `errorStatus`. Never log the key or the request headers.
- [ ] **Step 4: Run** — `0 failed`.
- [ ] **Step 5: Commit** — `"Gemini client and Keychain key store"`.

### Task 5: Settings, menu and key window

**Files:**
- Modify: `Sources/PipCore/PipSettings.swift` (`allowInternet: Bool`, default false; `geminiModel: String`, default `"gemini-3.8-flash"`)
- Create: `Sources/Pip/GeminiKeyWindow.swift`
- Modify: `Sources/Pip/AppDelegate.swift` (`setUpStatusItem`, status line)
- Test: `Sources/PipChecks/CoreChecks.swift` (defaults)

**Interfaces:**
- Consumes: `GeminiKeyStore`.
- Produces: menu items **Allow Internet** (checkmark, `toggleInternet`) and **Gemini API Key…** (`showKeyWindow`); `AppDelegate.keyStore`; `GeminiKeyWindowController.show(store:onSaved:)`.
- Copy (exact): window title "Gemini API Key"; field placeholder "Paste your key"; link text "Get a free key at aistudio.google.com/apikey"; note "Use a key from a project with no billing (AI Studio shows it as Free tier). When Allow Internet is on, your question, earlier answers and, when needed, a screenshot go to Google, which may use them to improve its products. Your voice stays on this Mac."; buttons "Save", "Remove".
- Behaviour: turning Allow Internet on with no key opens the window and leaves the checkmark off until a key is saved. Status line suffix `· online (Gemini)` / `· local`.

- [ ] **Step 1: Failing checks** — `expectEqual(PipSettings(defaults: fresh).allowInternet, false, "internetOffByDefault")`, `expectEqual(PipSettings(defaults: fresh).geminiModel, "gemini-3.8-flash", "geminiModelDefault")` (fresh = `UserDefaults(suiteName: "pipchecks-\(UUID())")!`).
- [ ] **Step 2: Run, expect failure. Step 3: Implement settings, then the window and menu.**
- [ ] **Step 4: Verify** — checks `0 failed`; `scripts/build-app.sh` succeeds; restart Pip; open the menu: both items present; Allow Internet with no key opens the window; Save with "dummy" then Remove leaves no Keychain item (`security find-generic-password -s local.pip.Pip.gemini` → "could not be found"). Screenshot the window and check the copy.
- [ ] **Step 5: Commit** — `"Allow Internet switch and Gemini key window"`.

### Task 6: Self-test with the user's key (user present)

**Files:**
- Modify: `Sources/Pip/AppDelegate.swift` (`--gemini-selftest` launch argument)
- Modify: `Sources/PipCore/LLM/GeminiProtocol.swift` (field names as confirmed), `Sources/PipCore/PipSettings.swift` (model if changed)
- Create: `docs/measurements/gemini-selftest.md`

**Interfaces:**
- Produces: confirmed `GeminiProtocol` field names; `GeminiProtocol.defaultThinking: ThinkingSetting?` (confirmed path + chosen value, or nil); confirmed `geminiModel` default.

- [ ] **Step 1: User steps** — the user creates a key at aistudio.google.com/apikey, checks AI Studio shows the project as Free tier, opens **Gemini API Key…**, pastes and saves, turns on Allow Internet. (Claude never types the key.)
- [ ] **Step 2: Implement `--gemini-selftest`** — runs in order, logging status code, first-text latency, total latency, `usageMetadata` if present, and the first event's top-level keys (never headers or key): (a) text "Reply with the word ok." ; (b) system prompt + history + "(Reply in Indonesian.)" ; (c) the latest debug capture JPEG + "What app is this?" ; (d) the same request with `thinking: nil` vs the candidate thinking setting, on 3 how-to questions ("How do I split a clip in CapCut?", "Di DaVinci Resolve, bagaimana cara menambahkan teks?", "Premiere Proでクリップを速くするには?").
- [ ] **Step 3: Run** — `open -n build/Pip.app --args --gemini-selftest`; read `~/Library/Logs/Pip/pip.log`.
- [ ] **Step 4: Adjust** — if a field was rejected (HTTP 400 naming the field), correct it in `GeminiProtocol` and its checks from the docs or error text, rerun. If `gemini-3.8-flash` rejects images on the free tier, switch the default to `gemini-3.6-flash` and rerun (c). Pick the thinking setting: lowest level unless its answers to the 3 questions are clearly worse (record the answers). Provoke a quota/error shape only if it happens naturally; otherwise record "quota error shape not observed" and keep `GeminiFailure.from` as is.
- [ ] **Step 5: Record and commit** — measurements doc with model, latencies, field names, thinking choice and answers; checks `0 failed`; commit `"Gemini self-test: confirmed request format, model and thinking setting"`.

### Task 7: Answer with Gemini, fall back to local

**Files:**
- Modify: `Sources/Pip/AppDelegate.swift` (answer path, network monitor, internet toggle cancels)
- Modify: `Sources/Pip/Overlay/OverlayController.swift` (`BubblePhase.answer` gains `brain: String`, header `Pip · <language> · <brain>`)
- Create: `Sources/PipEngine/Net/NetworkWatcher.swift` (`NWPathMonitor`, `var isUp: Bool`)
- Test: `Sources/PipChecks/BrainChecks.swift` (suite "AnswerFallback")

**Interfaces:**
- Consumes: `BrainChooser`, `GeminiClient`, `GeminiKeyStore`, `GeminiProtocol.defaultThinking`, `NetworkWatcher`, existing `PromptBuilder.messages`, `ScreenRouterClient`, `SentenceSplitter`, `Speaker`, `RepetitionGuard`, `ChatHistory`.
- Produces: `enum FallbackRule { static func shouldFallBack(error: Error?, gotText: Bool) -> GeminiFailure? }` in PipCore (nil = no fallback: either success, or text already given so keep it).

- [ ] **Step 1: Failing checks for the fallback rule**

```swift
expectEqual(FallbackRule.shouldFallBack(error: GeminiError.failure(.quota), gotText: false), .quota, "fallbackOnQuota")
expectEqual(FallbackRule.shouldFallBack(error: GeminiError.failure(.noText), gotText: false), .noText, "fallbackOnNoText")
expectEqual(FallbackRule.shouldFallBack(error: GeminiError.failure(.other("network:-1009")), gotText: true), nil, "fallbackAfterTextDoesNotRestart")
expectEqual(FallbackRule.shouldFallBack(error: nil, gotText: true), nil, "noFallbackOnSuccess")
expect(FallbackRule.shouldFallBack(error: CancellationError(), gotText: false) == nil, "noFallbackOnUserCancel")
```
(`FallbackRule` lives with `BrainChooser` in PipCore, next to `GeminiError`.)

- [ ] **Step 2: Run, expect compile error. Step 3: Implement the rule.**
- [ ] **Step 4: Wire the answer path** — in `answer(_:)`: build messages as today; `brain = chooser.choose(...)`; if `.online`, stream from `GeminiClient` into the same bubble/splitter/speaker/loop-guard code (factor the per-piece handling into one local function used by both brains); a timer of `firstTextTimeout` cancels the Gemini stream if no text yet and treats it as `.timeout`; on `shouldFallBack` non-nil → `chooser.recordFailure`, log `brain=online→local reason=<logReason>`, run the existing local request; on success → `recordSuccess`. `.keyRejected` also sets the status line "Gemini key not accepted". Log `brain=online|local reason=…` on every answer. Allow Internet toggled off → `interruptAnswer()` if the current answer is online. History records the final answer whichever brain gave it.
- [ ] **Step 5: Run checks, build** — `0 failed`; `scripts/build-app.sh` OK.
- [ ] **Step 6: Verify in the app (user present)** — (a) Allow Internet on: "What can you do?" → bubble `· online`, log `brain=online`; (b) switch off: same question → `· local reason=internet-off`; (c) on, in CapCut or DaVinci: "how do I split a clip here?" → screenshot sent (`screen=yes`), `· online`; (d) Wi-Fi off: question → `· local reason=offline`; (e) switch off during a long online answer → it stops at once. Record results.
- [ ] **Step 7: Commit** — `"Answer with Gemini when online, local fallback"`.

### Task 8: Network check, latency, docs

**Files:**
- Modify: `PLAN.md` (constraints: network rule; verification check 5), `README.md` (Allow Internet section, key setup, what is sent), `docs/measurements/gemini-selftest.md` (latency table)

- [ ] **Step 1: Network check** — with Allow Internet off, ask 3 questions while running `nettop -p $(pgrep -f build/Pip.app/Contents/MacOS/Pip) -L 1 -J bytes_in,bytes_out` (and `lsof -i -a -p <pid>`): only 127.0.0.1 connections. With it on: only 127.0.0.1 and Google addresses for the Gemini host (`lsof` shows the remote; confirm with `dig +short generativelanguage.googleapis.com`). Record output.
- [ ] **Step 2: Latency** — 5 online questions (2 with screenshot): release→first_audio from the log; compare with the local numbers already recorded.
- [ ] **Step 3: Update PLAN.md and README.md** with the network rule exactly as in Global Constraints and the user-facing steps from Task 5/6.
- [ ] **Step 4: Run checks** — `0 failed`.
- [ ] **Step 5: Commit** — `"Online brain: network check, latency, docs"`.
