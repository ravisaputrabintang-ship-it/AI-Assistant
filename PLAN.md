# Pip — a local, offline, cursor-side voice assistant for macOS

Status: **Approved 2026-12-12.** Step-by-step build plan: `docs/superpowers/plans/2026-12-12-pip-v1.md`.
Date: 2026-12-12. Working name "Pip" (my call, easy to rename).

---

## 1. What you asked for (in my words)

A native menu-bar app for your own use. You hold a hotkey and talk in any language.
When you let go, it reads your screen, answers out loud in the language you spoke,
shows its state and reply in a small bubble that follows your cursor, and can point
at things on screen. Everything runs on your Mac, costs $0 to run, and sends nothing
anywhere except to programs on your own Mac (localhost). Actions such as clicking or
typing come later (v2), and each one will need your OK.

## 2. What I found on your Mac (checked, not assumed)

| Item | Found | Effect on the plan |
|---|---|---|
| Mac | M1, **8 GB RAM**, 8 cores | Memory is the main limit. See §6. |
| macOS | **27.2.1** (build 26B131) | All needed APIs exist. |
| Disk | 46 GB free | Enough for the models (~6 GB). Xcode adds more. |
| **Xcode** | **Not installed.** Only the Command Line Tools (Swift 6.4.2, macOS SDK) | I can't run `xcodebuild` yet. See Approach A. |
| **Homebrew** | **Not installed** | You need to run the Homebrew installer once (it asks for your password). |
| Ollama, whisper.cpp | Not installed | setup.sh installs them. |
| ⌥Space global hotkey | **Test passed**: `RegisterEventHotKey(⌥Space)` returns status 0 on 27.2.1 | macOS 15.0 blocked Option-only hotkeys ([Apple forum](https://developer.apple.com/forums/thread/763878)). That block is not active here. I still check that key events arrive in milestone M1. |
| TTS voices | Installed: English (many), **Indonesian (Damayanti)**, Malay (Amira), plus about 35 other languages. **All are "default" (compact) quality.** | It works today. Enhanced or Premium voices sound much better and are a free download (README will explain how). |

Findings from docs that change the design:

1. **Homebrew's `whisper.cpp` (v1.9.6, renamed from `whisper-cpp`) is built with
   `-DWHISPER_BUILD_SERVER=OFF`.** So there is no `whisper-server` binary. It does
   install `whisper-cli` and the shared library `libwhisper` with its header. See Approach B.
2. **`qwen3-vl:4b` and `qwen3-vl:2b` point to the *thinking* versions** in Ollama.
   Those write a long hidden reasoning step first, which adds seconds. We must pull the
   `-instruct` tags ([tags page](https://ollama.com/library/qwen3-vl/tags)).
3. **Qwen3-VL gives point coordinates on a 0–1000 scale**, relative to the image, not in
   pixels ([Qwen3-VL grounding notes](https://deepwiki.com/QwenLM/Qwen3-VL/5.2-spatial-understanding-and-2d-grounding)).
   That makes pointing independent of how Ollama resizes the image internally. Mapping
   to the screen becomes simple and robust. (Qwen2.5-VL used absolute pixels of its own
   resized image, which is much more fragile.)
4. **Your example `qwen2.5vl:7b` (~6 GB) won't fit well in 8 GB** next to macOS, whisper
   and your browser. It would swap, and latency would collapse.
5. The Homebrew `ollama` (v0.40.21) runs as a background service with flash attention
   and a q8_0 KV cache already turned on. Both save memory.

## 3. Goals, non-goals, anti-goals

**Goals (v1):** features 1–6 from your brief, the 6 verification checks, $0, offline.

**Non-goals (v1):** acting on the screen (that's v2), wake word, always listening,
saving chat history to disk, App Store or notarized distribution, Intel Macs.

**Anti-goals (a failure even if it "works"):**
- Any network traffic beyond localhost from Pip, or from the local servers it uses.
- Screenshots written to disk outside debug mode.
- Anything that clicks, types or deletes without your explicit confirmation.
- Claiming a check passed without running it.

## 4. Approaches (the decisions that shape the build)

### A. Build system (Xcode is not installed)

| Option | Trade-off |
|---|---|
| **A1. Swift package + `build-app.sh`, plus an `.xcodeproj` added once Xcode is installed. Both use the same source folder. (Recommended)** | I can build, run and test right now with the Command Line Tools. The script makes a real `.app` (Info.plist, no Dock icon, permission texts) and signs it. When you install Xcode (free), I add the standard Xcode project on the same sources and check it with `xcodebuild`. |
| A2. Wait for you to install Xcode, then use an Xcode project only | Matches "standard Xcode project" exactly, but nothing can start until the download (several GB) finishes. |
| A3. Hand-write an `.xcodeproj` now | I can't build or check it without Xcode. That breaks "never claim it works without running it". Rejected. |

**Signing:** without Xcode, the app gets an "ad-hoc" signature that changes on every
build. macOS then forgets the Screen Recording grant (and Accessibility in v2) after each
rebuild. Two fixes: (1) once Xcode is installed, sign with your free Apple ID "Personal
Team" (recommended); or (2) create a self-signed code-signing certificate once in Keychain
Access. Until then, a rebuild means granting Screen Recording again.

### B. Speech to text (Homebrew has no whisper-server)

| Option | Trade-off |
|---|---|
| **B1. Link the Homebrew `libwhisper` directly into the app, through a tiny C module map. (Recommended)** | The model stays loaded, so there's no 0.5–1.5 s load per question. It gives per-language probabilities, which we need for Indonesian vs Malay (risk R4). No Swift packages needed. Cost: Pip depends on Homebrew's library, and a `brew upgrade whisper.cpp` can mean a rebuild. README will suggest `brew pin`. |
| B2. Run `whisper-cli` for each question | Simplest. Pays the model load every time. No language probabilities, only the top language. Kept as a fallback and for setup.sh smoke tests. |
| B3. Build `whisper-server` from source in setup.sh | Warm model over localhost, but it's a source build outside Homebrew. That goes against your "install via Homebrew". |

### C. Vision + language model (must fit 8 GB, must support pointing)

| Model (Ollama tag, verified) | Size | Notes |
|---|---|---|
| **`qwen3-vl:4b-instruct` (Recommended default)** | 3.3 GB | Trained for grounding (points and boxes, 0–1000 coordinates). Strong at many languages, including Indonesian. Fits, but it's tight. |
| `qwen3-vl:2b-instruct` (speed fallback) | 1.9 GB | About twice as fast and leaves room in memory. Weaker at reading screens and pointing. setup.sh pulls it too, so step 4 can compare the two. |
| `gemma3:4b` | 3.3 GB | Good at many languages, but not trained to output coordinates, so pointing would be unreliable. |
| `qwen2.5vl:7b` | ~6 GB | Too big for 8 GB in real use (see §2, point 4). |

The Ollama library now also lists newer vision models (e.g. `qwen4`, `molmo3` in 4b/8b,
`lfm3-omni` 2b). **I have not checked their sizes, languages or pointing ability**, so they
are not in this plan. Molmo-family models are known for pointing, so `molmo3:4b` is worth
a later benchmark against qwen3-vl. That's only if you want it, after v1 passes.

### D. Speech-to-text model

| Model (file, verified on Hugging Face) | Size | Notes |
|---|---|---|
| **`ggml-large-v3-turbo-q5_0.bin` (Recommended)** | 574 MB | The best accuracy at this size for many languages, including Indonesian. About 0.8–1 GB in memory. Multilingual, not a `.en` model. |
| `ggml-small-q5_1.bin` (fallback) | 190 MB | Faster and lighter. Clearly worse on Indonesian and mixed speech. |
| `ggml-silero-v6.2.0.bin` (voice detection) | 0.9 MB | Trims silence so whisper doesn't invent text from noise. |

### E. Push-to-talk hotkey

**Carbon `RegisterEventHotKey` (Recommended, tested above).** It sends separate press and
release events, needs **no permission**, and needs no dependency. The alternative is a
CGEventTap, which needs Input Monitoring permission for no gain. Default **⌥Space**; if it
clashes with another app (the ChatGPT desktop app uses it too), use ⌃⌥Space.

### F. Pointing

**F1. One pass (Recommended first).** The model answers normally. If you asked it to point,
it ends with one machine line:
`POINT {"point_2d":[x,y],"label":"Save button"}` (Qwen3-VL's own format, 0–1000).
Pip strips that line from speech and from the bubble, then animates the pointer.
**F2. Second pass, only if F1 is inaccurate:** a dedicated "find this element" request, and
optionally a zoomed crop around the first guess for a refined point. It's more accurate
but adds about 1–3 s. I will measure F1 first and report it honestly.

## 5. Architecture

### Modules (each one is built, tested and committed on its own)

| Module | Job | Apple API / tool |
|---|---|---|
| `App` | Menu-bar item, no Dock icon, menu (New chat, Model, Debug mode, Voices, Quit) | AppKit `NSStatusItem`, `LSUIElement` |
| `Hotkey` | ⌥Space press and release events | Carbon `RegisterEventHotKey` |
| `Audio` | Microphone to 16 kHz mono Float32 in memory, level meter, minimum length | `AVAudioEngine` + `AVAudioConverter` |
| `STT` | Transcribe, with language and its probabilities | `libwhisper` (Homebrew) via C module map |
| `LanguageDetect` | Choose the final language from whisper's probabilities and your preferred languages. Map to a name for the prompt and a locale for TTS. | Pure Swift |
| `ScreenCapture` | Capture the display under the cursor, already downscaled. Leave out Pip's own windows. JPEG in memory only. | ScreenCaptureKit `SCScreenshotManager` |
| `LLMClient` | Health check, streaming `/api/chat`, image as base64, timings. Rejects any host other than localhost. | `URLSession` to `127.0.0.1:11434` |
| `TTS` | Pick the voice for the language. Speak sentence by sentence while text streams in. Stop when you press the hotkey again. | `AVSpeechSynthesizer` |
| `Overlay` | Click-through bubble next to the cursor (state, language, streamed text) and the pointer animation | Borderless `NSPanel`, `ignoresMouseEvents`, SwiftUI content |
| `Session` | Chat history in memory (text only, last ~12 messages). Only the newest screenshot is sent. "New chat" clears it. | Pure Swift |
| `Permissions` | Check Microphone, Screen Recording (and Accessibility in v2). Clear prompt with a button that opens the right System Settings pane. | `AVCaptureDevice`, `CGPreflightScreenCaptureAccess`, `x-apple.systempreferences:` links |
| `ToolExecutor` | **v2 only.** Open app or URL, type, click, each behind a confirmation panel. | `NSWorkspace`, AX API, `CGEvent` |
| `Metrics` | Latency timestamps for each step, written as JSON lines to `~/Library/Logs/Pip/latency.jsonl` | — |

### Data flow

```
⌥Space DOWN ─► Hotkey ─► Coordinator: state = listening
                 ├─► Audio.start()                         (mic → 16 kHz buffer)
                 ├─► ScreenCapture(display under cursor)   (done while you talk; off the critical path)
                 └─► Overlay: "Listening…"
⌥Space UP ───► Audio.stop() ─► STT ─► {text, lang, probs}
                 ─► LanguageDetect ─► final language (e.g. id / "Indonesian")
                 ─► Overlay: "Thinking… · Indonesian"
                 ─► LLMClient.chat(system prompt + history + {text, screenshot})  ── streaming
                        ├─► PointParser: removes POINT line ─► Overlay pointer animation
                        ├─► Overlay: streamed text
                        └─► SentenceSplitter ─► TTS (voice for that language) ─► "Speaking…"
                 ─► Session: save user text + assistant text
```

**System prompt** (as you specified, plus pointing rules):
"Always reply in the user's language: {detected_language}. If the user mixes languages,
answer in the main one. Keep answers short and spoken-style. You can see a screenshot of
the user's screen. If asked where something is or to point, end with one line:
`POINT {"point_2d":[x,y],"label":"..."}` using 0–1000 coordinates of the screenshot."

**Possible speed trick (to test in M5, not promised):** Ollama reuses the start of a
prompt it has just processed. Pip could send the screenshot as soon as you *press* the key,
so the image is processed while you talk. Then the real question only adds the text. If it
works, it removes about 2–4 s. It needs the language line placed after the image, not in
the first system message. I will only use this if measurements show it works.

### Coordinates (Retina and multiple displays)

1. Capture the display under the cursor at a set size (default longest side 1024 px). I
   ask ScreenCaptureKit for that size directly, which is cheaper than full 2× Retina.
2. The model returns (x, y) on 0–1000. Then
   `x_pt = display.frame.minX + x/1000 × display.frame.width` (same for y). This uses the
   display's frame in **points** in global coordinates with the top-left origin. Retina
   scale drops out entirely.
3. Convert to AppKit's bottom-left coordinates for the overlay window:
   `y_appkit = primaryDisplay.height − y_global`. Unit tests cover displays at negative
   origins, above or left of the main one, and mixed scale factors.

## 6. Memory budget (estimates, to be measured in M5 and M7)

| Part | On disk | Estimated memory when loaded |
|---|---|---|
| macOS + your usual apps | — | 4–5 GB (depends on your browser) |
| qwen3-vl:4b-instruct | 3.3 GB | ~4.0–4.5 GB (vision encoder + 8K context) |
| *or* qwen3-vl:2b-instruct | 1.9 GB | ~2.5 GB |
| whisper large-v3-turbo q5_0 | 574 MB | ~0.8–1.0 GB |
| Pip | — | ~100–150 MB |

With the 4b model, the local AI stack uses about 5–5.5 GB, so **an 8 GB Mac will be under
memory pressure when a browser is open**. Controls: `num_ctx` 8192, the q8_0 KV cache, a
1024 px screenshot, a configurable keep-alive (default 30 min, then Ollama unloads the
model), and a one-click switch to the 2b model. I will measure memory pressure and swap
while running the 5 test runs.

## 7. Latency budget (hotkey release → first spoken word; target 5 s, to be confirmed)

| Step | Estimate (4b) | Estimate (2b) |
|---|---|---|
| Stop recording, convert | ~50 ms | ~50 ms |
| Speech to text (~5 s of speech, Metal) | 0.8–1.5 s | 0.8–1.5 s |
| Screenshot | 0 (taken during key press) | 0 |
| Image + prompt processing (~640 image tokens) | 2–4 s | 1–2 s |
| First sentence generated | 0.5–1 s | 0.3–0.6 s |
| Speech starts | 0.1–0.2 s | 0.1–0.2 s |
| **Total** | **~3.5–6.5 s** | **~2.3–4.3 s** |

These numbers are estimates. The 5 s target is borderline with 4b unless the speed trick
works. Step 4 of your process gives real numbers over 5 runs for both models, with the
trade-off in speed versus quality.

## 8. Permissions

| Permission | When | Handling |
|---|---|---|
| Microphone | First hotkey press | Usage text in Info.plist. If denied: bubble with "Open Microphone settings" button. |
| Screen Recording | First capture | `CGRequestScreenCaptureAccess()`. If denied: prompt with a button to the Screen Recording pane, plus a note that macOS may need Pip restarted. Pip still answers voice-only questions without it. |
| Accessibility | **v2 only** | Asked only when you first approve an action. |
| Ollama not running | Every question (fast `GET /` check) | "Ollama isn't running. Start it with `brew services start ollama`." The menu shows a red dot, and Pip speaks a short fixed message. |
| Model missing | Startup (`/api/tags`) | Shows the exact `ollama pull …` command. |

## 9. Language handling

- Whisper auto-detects. Mixed Indonesian + English is assigned to whichever language
  dominates, which matches your rule.
- **Indonesian vs Malay (risk R4):** whisper often labels Indonesian speech as Malay.
  Pip keeps a "languages I speak" list (default: English, Indonesian, Japanese; editable
  language). If whisper's top pick is outside the list and a listed language is close
  in probability, Pip picks the listed one and re-runs that clip with the language fixed.
  That re-run happens only on such a mismatch.
- Voice choice: Premium, then Enhanced, then default voice for that language. Region
  follows your Mac's locale (e.g. en-US over en-GB). If the language has no voice
  installed, Pip uses the default voice, shows "No voice for X installed", and gives the
  exact System Settings path to download one.
- Very short or silent clips (under 0.4 s, no speech found, or a high no-speech score) are
  dropped quietly instead of sent to the model.

## 10. Dependencies (each justified)

| Dependency | Why | Cost |
|---|---|---|
| Homebrew | Your choice. It installs and updates the two tools below. | Free |
| Ollama (Homebrew, v0.40.21) | Runs the vision model locally with a simple localhost API | Free |
| whisper.cpp (Homebrew, v1.9.6) | Multilingual speech to text with language detection; `libwhisper` is linked into Pip | Free |
| **Swift packages: none** | The hotkey, audio, capture, TTS, overlay and HTTP all use Apple frameworks | — |
| Python: none | setup.sh is plain bash + curl | — |

## 11. Downloads (need your OK; listed with source and size)

| What | From | Size |
|---|---|---|
| Homebrew installer (**you run this**, it asks for your password) | github.com/Homebrew/install (official) | small |
| `ollama`, `whisper.cpp` + their libraries (ggml, llama.cpp, sdl2-compat) | Homebrew bottles | roughly 100–400 MB |
| `qwen3-vl:4b-instruct` | Ollama registry | 3.3 GB |
| `qwen3-vl:2b-instruct` | Ollama registry | 1.9 GB |
| `ggml-large-v3-turbo-q5_0.bin` | huggingface.co/ggerganov/whisper.cpp | 574 MB |
| `ggml-small-q5_1.bin` (fallback, optional) | same | 190 MB |
| `ggml-silero-v6.2.0.bin` | huggingface.co/ggml-org/whisper-vad | 0.9 MB |
| Xcode (optional, for the Xcode project and stable signing) | Mac App Store | several GB |

Total for models: about 6 GB. setup.sh checks each model file's size and that it loads.

## 12. Milestones (build → run → test → commit, one at a time)

`git init` first. One commit per working milestone. After each one I report: what works,
how it was tested, known bugs.

| # | Milestone | How it is tested |
|---|---|---|
| M0 | `setup.sh` (brew installs, model downloads, smoke tests) | Ollama answers about a test image; `whisper-cli` transcribes the bundled sample plus Indonesian and English clips made with `say` |
| M1 | Menu-bar shell + hotkey | Run it; ⌥Space press and release events appear in the log; no Dock icon |
| M2 | Audio | Record 3 s; check sample rate, length and level (in debug mode, also a WAV) |
| M3 | STT + LanguageDetect | Unit tests on the `say` clips (en, id, third language); timing logged |
| M4 | Screen capture | Captures the display under the cursor at the right size; Pip's windows left out; nothing on disk unless debug mode |
| M5 | LLMClient | Streaming against Ollama; Ollama-down error; host check; speed-trick experiment |
| M6 | TTS | Right voice per language; speech starts before the full reply arrives; fallback message |
| M7 | Overlay + full pipeline + Metrics | End to end; latency JSON lines written |
| M8 | Pointing | Test bench window with buttons at known positions (exact error in points, no Accessibility needed) + real UI elements |
| M9 | Session memory, New chat, permission prompts | A follow-up question uses the earlier context; New chat forgets it; denied permissions show the right button |
| M10 | Verification report (§13) | Run each check; any failing one marked FAILED with the cause |
| M11 | Xcode project (once Xcode is installed) | `xcodebuild` builds the same sources; Personal Team signing |
| v2 | ToolExecutor | Only after v1 passes; every action behind a confirm panel (default: Deny) |

Automated tests use pure-logic unit tests: coordinate mapping, POINT parsing on a
stream, sentence splitting (including languages without spaces), voice choice and
language choice. Hardware parts (mic, screen, speakers) are tested by running the app.
I can't speak into your microphone myself, so checks 1–4 need you to talk to it.
Clips made with `say` are only a cleaner stand-in for real speech in automated tests.

## 13. Verification plan (your 6 checks)

| Check | How I will run it |
|---|---|
| 1. Five runs in a row, no crash | You do 5 hotkey questions; I read the logs and crash reports (`~/Library/Logs/DiagnosticReports`) |
| 2. Three languages | The same question in English, Indonesian and the third language. I check the transcript, detected language, reply language and voice in the logs. |
| 3. "What's on my screen?" | Compare the answer with the debug screenshot from that run |
| 4. Pointing within ~30 px | Test bench: 10 targets, error measured exactly. Plus 3 real UI elements measured from debug screenshots. I report the hit rate and median error, honestly. |
| 5. No traffic beyond localhost | `nettop` / `lsof -i` on Pip (whisper runs inside it) and `ollama` during use; also confirm Ollama listens only on 127.0.0.1 |
| 6. Latency over 5 runs | From `latency.jsonl`: per-step and total, both models, with a table |

## 14. Risks

| # | Risk | Mitigation |
|---|---|---|
| R1 | 8 GB RAM: swapping makes latency jump | §6 controls; switch to 2b; measure memory pressure |
| R2 | 5 s target missed with 4b | Speed trick, smaller screenshot, 2b model; report real numbers |
| R3 | A small local model points inaccurately | F2 second pass with a zoomed crop; honest accuracy report |
| R4 | Whisper labels Indonesian as Malay; short clips mis-detected | Preferred-language bias + fixed-language re-run (§9) |
| R5 | Whisper invents text on silence | Voice detection model, minimum length, no-speech threshold |
| R6 | `brew upgrade` changes `libwhisper` | Startup check with a clear message; README: `brew pin whisper.cpp ggml` |
| R7 | Permissions reset after rebuilds (ad-hoc signing) | Fixed 12/12: self-signed "Pip Local Signing" cert in the login keychain (scripts/make-signing-cert.sh, user's OK); build-app.sh signs with it |
| R8 | macOS periodically asks again about Screen Recording | Can't be avoided; README explains it |
| R9 | The model replies in the wrong language | Language name in the system prompt and again next to the question; tested per language |
| R10 | ⌥Space taken by another app | ⌃⌥Space fallback (registration also tested OK). **Confirmed 2026-12-12 on this Mac**: Google's Gemini.app also binds ⌥Space for its own floating chat, so pressing it triggers both apps. Switched this install to ⌃⌥Space via `defaults write local.pip.Pip hotkey controlOptionSpace`. |
| R11 | Default voices sound robotic | README: download Enhanced or Premium voices (free) |
| R12 | The speed trick doesn't work in Ollama | Only a bonus; the plan doesn't rely on it |
| R13 | `swift test` needs Xcode's test frameworks (**confirmed 2026-12-12**: neither XCTest nor swift-testing works with the Command Line Tools) | Checks run as `swift run PipChecks` until Xcode is installed (M11) |

## 15. Project layout

```
Personal AI Agent/
  PLAN.md  README.md  setup.sh
  Package.swift                 # builds with Command Line Tools
  Pip.xcodeproj                 # added in M11, same sources
  Sources/Pip/{App,Hotkey,Audio,STT,LanguageDetect,ScreenCapture,LLMClient,TTS,Overlay,Session,Permissions,Metrics}/
  Sources/CWhisper/module.modulemap   # links Homebrew libwhisper
  Resources/Info.plist  Resources/Pip.entitlements
  Tests/PipTests/
  scripts/build-app.sh  scripts/netcheck.sh  scripts/latency-report.sh
```

Models live in `~/Library/Application Support/Pip/models/`. Debug data (only when
debug mode is on) goes to `~/Library/Application Support/Pip/debug/`.

## 16. Open items I need from you

1. ~~Third language~~ **Japanese** (decided 2026-12-12; voice: Kyoko, installed).
2. **Xcode:** install it now (my recommendation; it's free, and I start with the Command
   Line Tools build meanwhile), or stay with the Command Line Tools build only.
3. **Approval of the downloads in §11** (about 6 GB of models + Homebrew packages).
4. The UI element for check 4. If you have no preference, I'll use the test bench plus
   three real ones (e.g. Safari's address bar, the Wi-Fi icon, a Finder toolbar button).

## 17. My calls (please check)

App name "Pip"; the 1024 px screenshot default; the display under the cursor counts as
the "active display"; chat history kept in memory only (never on disk); JPEG for
screenshots; a 30-minute model keep-alive; ⌃⌥Space as the backup hotkey; the
preferred-language bias for Indonesian vs Malay.


### Findings during M3 (2026-12-12)

- **Language detection uses a short window, transcription the full one.** Detection on its own whisper state with `audio_ctx` 512 (~first 10 s): 2.1 s → 0.6 s, right on all 8 test clips. The same window for transcription made 12.7–12.8 s Indonesian/Japanese clips loop for 8–16 s, so transcription keeps the full 30 s window. Speech-to-text: ~4.3 s → ~2.8 s.
- **Homebrew's ggml loads its CPU/Metal backends as plug-ins**: Pip calls `ggml_backend_load_all()` before loading whisper, as `whisper-cli` does.
- **Homebrew's libwhisper is built for macOS 27**, so Pip now needs macOS 27 (fine on this Mac).
- **Real-voice test (first try):** Indonesian ✅ (89%), English ✅ but close (en 51% vs id 45%), **Japanese ❌, not a Pip fault**: the user doesn't speak Japanese and read the romaji guide aloud; whisper heard Indonesian phonetics (id 96%) and wrote romaji. For check 2, Japanese is tested by playing the Kyoko voice through the speakers into the real microphone while the hotkey is held.


### Decision: default model is qwen3-vl:2b-instruct (2026-12-12)

The user chose the 2b model after the M5 measurements (docs/measurements/prefix-cache.md): on this 8 GB M1 the
4b model runs 30% on the CPU and needs 13–22 s to read a new screenshot; 2b runs fully on the GPU (~6 s, and it
can overlap with speaking via prewarm). 4b stays available as a setting for slower, more careful answers.

### Design reference: chat box (2026-12-12)

If Pip ever gets a typed chat box, it follows the user's reference image `docs/design/chat-box-reference.webp`:
a wide rounded box in gold/yellow with thick hand-drawn black outlines (watercolour texture), a small gold crown
on the top-left corner, placeholder text top-left, an expand icon top-right, and along the bottom a round "+"
button, black pill buttons ("Share screen", a model/mode picker), a mic icon and a round waveform (voice) button
on the right. v1 has no chat box (voice + cursor bubble only), so nothing is built from it yet.

### Finding: whisper misjudges this user's language by voice (2026-12-12)

On the user's real clips whisper's sound-based guess was wrong both ways: English judged Indonesian at 96% (text
still came out English), Indonesian judged English at 33% (misheard). Listening to the whole 30 s window was worse
(guessed Russian) and 3.5× slower. Fix (`LanguageCheck`): (1) Apple's on-device text detector overrules whisper
when the written text is ≥90% one of the user's other languages; (2) when whisper's top guess is under 40%, the
clip is transcribed again in the home language (first system language Pip speaks; here `id`) and kept only if
the text really is in that language. Replaying all 21 saved clips: both failures fixed, no other clip changed.
Cost: +~3 s only on unsure clips. The 40% line sits between two real clips (33% wrong, 51% right): thin evidence.
