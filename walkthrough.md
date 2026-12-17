# Manual smoke verification

## 2026-12-17: wake word, reopen, approval, quit

| Area | Result |
|---|---|
| Mic reaches the wake detector (echo cancellation off) | Verified in the log (`wake monitor` lines). Real-voice "Hello Pip": not yet tested |
| Opening Pip again shows the Control Center | Verified with `open build/Pip.app` |
| Wake phrase that is slow, paused (200 ms) or after other words | Verified by replaying a generated voice with `pipctl wake`; real voice not yet tested |
| Quit does not crash | Crash reproduced before the fix; 3 quits after it wrote no crash report |
| One approval before typing or clicking | Logic checks only; not tried live |
| Failed or cut-off task is not reported "Done." | Logic checks only; not tried live |
| No screen action without the Esc stop switch | Not tried live |

## 2026-12-17: model switch, settings fixes, idle load

| Item | Result |
|---|---|
| Online model `gemini-4-hydrogen` (free tier per Google's pricing page), Flash-Lite as quota backup | Self-test passed, including a tool round trip. The quota switch itself was not triggered. |
| Tool follow-up sends Gemini's thought signature back | Checked in PipChecks and in the self-test |
| First word: Hydrogen about 2.2 to 4.2 s, Flash-Lite about 0.6 to 1.4 s | Measured with the self-test, one run each |
| Sidebar pages, Refresh Status | Clicked, worked |
| Typed settings saved without Return | Checked at view-model level; not clicked through live |
| Mic meter after reopening the window, Automation "Request" removed | Not checked live |
| Preview Voice, Run, Open Settings, pickers, toggles | Not tested |
| Idle processor use | About 120% before, about 9% after (voice detector uses one thread) |
| Memory | About 760 MB, mostly the speech model; unchanged |
| Dropdowns not opening (window floating over a full-screen app) | Reproduced with TextEdit in full screen; fixed by becoming a regular app before the window is made. Dropdown opened after a restart and after close and reopen, both started from a full-screen app. |

## 2026-12-17 — Offline mode removed, and the "Pip keeps answering itself" loop

**Why:** the user asked to delete the offline mode (Ollama and the local model) so Pip runs on a small Mac, and reported that Pip keeps looping a word after a chat.

**What was found (log, not a guess):** at 01:15–01:17 and 01:36–01:38 UTC the log shows, in a cycle: `voice barge-in triggered` → `stt … transcript: I'm sorry.` (or `maksudnya` / `Maksudnya...`) → a new turn → Pip answers → barge-in again. The "wake heard:" lines in the same minutes read Pip's own sentence back ("I'm sorry, but I don't understand your…"). So Pip's voice came back through the microphone (echo cancellation is off: `aec=false`), counted as the user talking over Pip, and its capture was answered as a new question.
Two gaps: (1) the barge-in level check compared the microphone with the *neural* voice's output level only; the system voice (used whenever the neural voice falls back) reports none, so the bar was 0.04 and Pip's own voice (~0.1) cleared it; (2) nothing stopped a transcript of Pip's own words from becoming a question.

**Changes:**
- Removed: `OllamaClient`, `OllamaProtocol` (`ChatMessage` kept in `ChatMessage.swift`), `LocalModelKeeper`, `NDJSONLineBuffer`, `ScreenRouterClient`, the model prompt/examples of `ScreenRouter`, `answerLocally`, the local prewarm/load/unload, `BrainMode`, the saved `model` and `brainMode` settings (forgotten at launch by `removeRetiredLocalModelKeys`), the Routing Mode picker and Local Ollama Model field, `pipctl ask`.
- `Brain.local` is now `Brain.unavailable`; `OnlineFailureAction.local` is now `.unavailable`. When Gemini can't answer, Pip says why (`OfflineNotice`: internet off, no key, offline, quota, key rejected, busy) instead of loading a local model. OS fast-paths (open app, volume, …) still work offline.
- Loop fix 1: `AudioDuckingController` assumes a 0.2 RMS leak when the output level is not measured, and 1.8× the measured level otherwise (was 1.35×).
- Loop fix 2: `EchoGuard` (PipCore) remembers what Pip said in the last 20 s; a hands-free or barge-in transcript that is only those words is dropped (`stt dropped echo of Pip's own voice`). The hold-the-hotkey path is not checked: that is a deliberate press.
- New checks: `OnlineOnlyChecks` (EchoGuard, barge-in leak, OfflineNotice, retired settings).

## 2026-12-17 — Quota-aware model choice, Flash-Lite main
- The user chose `gemini-3.5-flash-lite` as the main model (first word 0.6 to 1.4 s against Hydrogen's 2.2 to 4.2 s); `gemini-4-hydrogen` is now the quota backup. A saved Hydrogen choice moves to Flash-Lite once at launch (`migrateGeminiModelToFlashLite`).
- When the main model hits quota, Pip uses the backup for 15 min instead of asking the main one first. The neural voice is skipped for 10 min after a quota error (1 min otherwise). The 15-minute pause now says "free limit is used up" or "key not accepted" instead of the generic message. Checks: `QuotaAwareChoices`. Not measured live: Gemini quota was used up that day.

## 2026-12-17 — Model list and Gemini usage in settings
- Intelligence & Tools: a Model picker (Flash-Lite, Hydrogen, plus a custom id) and a "Gemini Usage" panel: requests, tokens and free-limit hits per model, for today and the last 30 days. The counts are Pip's own (from each reply's `usageMetadata`), stored as numbers only in UserDefaults. Google does not report remaining quota or credit to apps, so the panel says cost is $0.00 (free tier only) and points to aistudio.google.com/usage. Checks: `GeminiUsageCounts`.
- Not verified: the panel was not looked at on screen, and no live Gemini request was counted (quota was used up that day).

## 2026-12-17 — Gemini model fallback chain
- When a model's free quota is used up, Pip now tries the next model in `PipSettings.geminiFallbackModels` (`gemini-4-hydrogen`, then `gemini-3-flash-preview`), remembering each exhausted model for 15 min (`BrainChooser.recordModelQuota`, `ModelChain`). Each model has its own daily quota. Checks: `QuotaAwareChoices`.
- Not verified: whether `gemini-3-flash-preview` has free-tier access on this key (Google's docs don't list free limits per text model; the AI Studio rate-limit page does), and nothing was tried live (quota was used up).

## 2026-12-17 — Quota reset timer
- The Gemini Usage panel shows "Free quota resets in Xh Ym (at HH:MM your time)", counting down to midnight Pacific time (`QuotaReset`, updated every 30 s). It is Google's published daily reset time, not a value Google reports per key. Checks: `QuotaResetTime`. Not verified: the panel was not looked at on screen.
