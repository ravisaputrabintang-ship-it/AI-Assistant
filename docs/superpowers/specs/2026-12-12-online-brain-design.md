# Pip online brain: Gemini when online, local AI when offline

Date: 2026-12-12. First of five follow-on projects the user asked for (order agreed in conversation):
1. **this one**: online/offline switch with a smarter AI when online;
2. Mac apps offline (reminders, calendar, alarms, notes);
3. control my Mac (clicking and typing, each with the user's yes);
4. Google Docs (update a report);
5. CapCut (guide and simple steps; CapCut has no official API).

## Intent

The user wants Pip to be more capable. Their main example is asking, in real time, how to do things
in DaVinci Resolve, Adobe apps and CapCut while looking at them. The local 2b model (qwen3-vl:2b-instruct)
knows little about those apps and is weak at reasoning; it is the main limit. When the Mac is online,
Pip should use a much stronger free cloud model that can read the screenshot. When offline, Pip keeps
working exactly as today.

## User decisions (verbatim or as decided in conversation)

- Pip should run "both online and offline". Offline: only local things. Online: "connect to internet like
  what it should and can do". This relaxes the original rule "Zero network calls except to localhost"
  for the online case only.
- Still $0: "only if its free". No paid services, no subscriptions, no billing account.
- Brain when online: **option B, Google Gemini API free tier**, with the local model as fallback.
- The user accepted, after being told: Google's terms say the API is for "professional or business
  purposes, not for consumer use"; users must be 18+; on the free tier Google uses submitted content
  (questions, screenshots, answers) to improve its products; the free daily limit is not published;
  the free tier is limited to available regions.

## Goals

- With **Allow Internet** on, a Gemini API key saved, and the network reachable: Pip's answers come from
  Gemini, with the screenshot attached when the screen router says the question needs it.
- Otherwise (Allow Internet off, no key, offline, Gemini error, quota exhausted, too slow): the answer
  comes from the local Ollama model, as today, without the user having to do anything.
- The user can always see which brain answered (bubble header: `Pip · Indonesian · online` /
  `· local`), and can switch the internet off from the menu bar.
- Everything else stays as it is: push-to-talk, whisper speech-to-text (local), spoken replies
  (AVSpeechSynthesizer, local), language handling, session memory, interruption, loop guard.

## Non-goals (later projects or never)

- Mac apps, Mac control, Google Docs, CapCut (projects 2–5).
- Other cloud providers, paid tier, a billing account.
- Web search or browsing tools for Gemini (no grounding/search tool in this project).
- Sending audio to the cloud. Speech-to-text and speech output stay on the Mac.

## Anti-goals (would make this a failure even if it works)

- Any cost to the user.
- Any network traffic other than localhost and Google's Gemini endpoint; any traffic at all with Allow
  Internet off.
- The API key appearing in logs, debug files, crash output, UserDefaults or the repository.
- Pip going silent or showing a raw error when Gemini fails: it must fall back to the local model.
- Screenshots written to disk outside debug mode (unchanged rule).

## Constraints

- Swift + AppKit/SwiftUI, no new dependencies (URLSession, Network.framework, Security.framework only).
- Commands Line Tools build (SwiftPM), checks via `swift run PipChecks`.
- "Do not invent API endpoints, model tags, or framework methods": the Gemini request/response details
  below come from Google's docs, but the docs leave some unstated (see "Unverified"). The first build step
  is a tiny real request with the user's key that confirms them before anything else is built on them.
- Mac: M1 Air, 8 GB RAM, under heavy memory pressure (swap ~7 of 8 GB).

## Approaches considered

- **A. Local model plus web lookups**: private, but answers stay basic and a free keyless web search is
  doubtful. Not chosen.
- **B. Gemini free tier online, local model offline (chosen by the user)**: far better at app how-to and
  reading screenshots; data goes to Google and may be used for training; unknown daily limit.
- **C. Bigger local model**: doesn't fit in 8 GB alongside the user's apps. Dropped.

## Design

### What the user sees

- Menu bar menu gains:
  - **Allow Internet** (checkmark). Off by default. Turning it on without a saved key opens the key window.
  - **Gemini API Key…** opens a small window: a secure text field, a link to
    `https://aistudio.google.com/apikey`, **Save** and **Remove** buttons, and one line saying what is sent
    to Google and that Google may use it to improve its products. The user pastes the key themselves.
  - The status line shows the brain: `Pip — idle · online (Gemini)` or `· local`.
- Bubble header shows `online` or `local` next to the language for each answer.
- When Pip falls back mid-use, the bubble header says `local` and the log says why (no pop-ups).

### Which brain answers (per question)

Online brain is used when all are true: Allow Internet is on; a key is saved; the network path is
satisfied (Network.framework `NWPathMonitor`); Gemini is not in a back-off period. Otherwise local.

Fallback to local, for this question, if Gemini: fails to connect, returns an HTTP error, returns no
text, or gives no first text within **8 s** of the request. Rate-limit/quota errors (HTTP 429, or an error
whose status says resource exhausted) start a **back-off of 15 minutes** during which all questions go
local; then Pip tries Gemini again. Other errors back off 1 minute. If a fallback happens after some
Gemini text was already shown/spoken, Pip keeps what was said and does not restart locally (rare; avoids
saying things twice).

### Request to Gemini

- Same conversation content as the local model gets: Pip's system prompt (PromptBuilder, including the
  POINT line instructions when a screenshot is attached), the session history (text only), and the
  question with "(Reply in X.)". Screenshot (the same 1024-px JPEG, in memory) attached only when the
  screen router says so. No temperature sent (Google says Gemini 3.6+ ignores it).
- Thinking (builder's question, my call): Flash models think by default, which delays the first text and
  may count against the output cap. Decided after the self-test (12/12): Pip sends no thinking field, so the
  model default applies (minimal on flash-lite) and speech starts quickly. The output cap for Gemini is set separately from the local one (start: 1024 tokens) so
  thinking can't use up the answer. The tiny test measures first-text time and answer quality with
  thinking at minimum and at default on 3 app how-to questions; if minimum is clearly worse, the plan
  raises the level and the first-text timeout together. The thinking field name is among the things the
  tiny test confirms from the docs before use.
- Streaming, so speech starts at the first sentence, as today.
- Model: default `gemini-3.5-flash-lite` (free tier, image input confirmed). Measured 12/12: first text
  0.3-0.7 s vs 28-43 s (and timeouts) for `gemini-3.8-flash`. Stored as a setting (`geminiModel`) with that default.
- Screen router (yes/no "needs the screen?") stays local and runs before the request, as today.

### Network rule

- `LocalOnly` becomes a host allowlist: localhost always; `https://generativelanguage.googleapis.com`
  only when Allow Internet is on. Every request still passes this check before it is sent; a Gemini
  request with Allow Internet off is refused in code, not only in the UI.
- PLAN.md constraint updated to say exactly this. Verification check 5 becomes: with Allow Internet off,
  only localhost traffic; with it on, only localhost and the Gemini host (`nettop`/`lsof -i` on Pip).

### Order of building (builder's question, my call)

The user can't type in a terminal, so the key never goes through a command line. Build first what needs no
network: the brain chooser, host allowlist, request encoding and stream parsing with their checks, then the
Keychain store and the key window. Then the user pastes the key into the window, and the tiny real
request runs from inside Pip (a hidden debug action, e.g. `--gemini-selftest`), so no other program needs
the Keychain item. Only then is the request format fixed and the answer path switched over.

### No-cost safeguard (builder's question, my call)

A key from a Google Cloud project with billing turned on is charged at paid rates, and nothing in the API
says which tier a key is on. So: the key window says "Use a key from a project with no billing (AI Studio
shows it as Free tier)". Before the first use, the user confirms in AI Studio that the key's project is on
the free tier. Pip never creates or links billing.

### Key storage

- Keychain generic password (service `local.pip.Pip.gemini`), read when needed, never logged. The key
  goes only in the `x-goog-api-key` request header (never in the URL). Debug mode never writes it.

### Logging (for honest latency/fallback reporting)

- `brain=online|local reason=<no-key|internet-off|offline|backoff|timeout|http-429|http-<code>|error>`
  per answer, plus existing latency lines. No question text beyond what debug mode already logs.

## Unverified (from Google's docs, 12/12) — confirm with the tiny test before building

Documented: `POST /v1beta/models/{model}:streamGenerateContent`; key header `x-goog-api-key`; host
`https://generativelanguage.googleapis.com` (seen in other examples on the same docs); content roles
`user` / `model`; parts with `text` or `inlineData {mimeType, data}`; response
`candidates[].content.parts[].text`. Not clearly stated: the `alt=sse` streaming format for
streamGenerateContent, the exact `systemInstruction` / `generationConfig.maxOutputTokens` field names,
and the error JSON and status codes for quota errors. The tiny test checks each and the design adjusts
to what it finds.

## Left to the builder

- File layout and type names (a `GeminiClient` beside `OllamaClient`, a brain chooser in PipCore with
  checks, an `InternetSetting`/key store); the SSE parsing; the key window's exact layout.
- Whether Allow Internet is remembered after restart (default: yes, in UserDefaults; the key is not),
  redirects to other hosts (refused by the allowlist), timeouts counting as "other errors" (1-minute
  back-off), whether an online answer waits for the local warm-up (no).
- How the brain chooser is unit-checked (pure logic: inputs → online/local + reason; back-off timing).

## Verification for this project

1. Checks for: brain choice (every reason), back-off timing, allowlist (Gemini host only when allowed,
   https only), request JSON shape, SSE chunk parsing, key never in logged text.
2. Tiny real request with the user's key (text, then text + image): records model, latency, response shape.
3. In the app, with the user: the same question online and with Allow Internet off; a screen question
   online (e.g. "how do I cut a clip here?" in CapCut/DaVinci); unplugged Wi-Fi → local; network check
   with `nettop`/`lsof` in both modes. Latency logged for 5 online runs.
