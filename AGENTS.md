# Pip — Agent & Contributor Engineering Guide

Pip is a privacy-conscious, low-latency, hands-free AI assistant answering through Google Gemini (there is no offline model; OS fast-paths such as opening apps work offline), universal OS automation, wake-word detection, neural TTS, real-time geolocation/weather, and desktop-mobile companion workflows.

---

## 1. Target Repository & Folder Structure

```text
Personal AI Agent/
├── AGENTS.md                         # Engineering rules, architecture boundaries, verification (this file)
├── Package.swift                     # Swift 6 workspace (macOS/iOS shared packages + macOS app targets)
├── Resources/
│   ├── Info.plist                    # All required macOS TCC usage descriptions
│   ├── Pip.entitlements              # Hardened runtime & capability entitlements
│   └── Assets/                       # App icons, audio chimes, theme tokens
├── Vendor/                           # Bundled xcframeworks / ONNX / whisper binaries (no host Homebrew runtime deps)
├── Sources/
│   ├── CWhisper/                     # System/bundled C bridge to whisper.cpp + ggml
│   ├── PipCore/                      # PURE Swift 6 logic — ZERO AppKit, AVFoundation, Carbon, or OS UI imports
│   │   ├── Audio/                    # AudioClip, AudioMath, AudioGate, SPSCRingBuffer, EchoGuard
│   │   ├── Automation/               # AutomationDriver protocol, ControlAction, ExecutionPolicy (Tier 0-3), ControlRules
│   │   ├── Context/                  # ContextEnvelope, PromptBuilder
│   │   ├── Language/                 # Transcript, LanguageChooser, LanguageCheck, MadeUpPhraseFilter
│   │   ├── LLM/                      # ChatMessage, BrainChooser (+ OfflineNotice), GeminiProtocol, RepetitionGuard
│   │   ├── Net/                      # Capability-scoped NetworkPolicy
│   │   ├── Overlay/                  # OutputPanelPlacement, ThemeTokens
│   │   ├── Settings/                 # PipSettingsStore, AppPaths, Preference models
│   │   ├── Tools/                    # Typed ToolRegistry & JSON schemas
│   │   └── TTS/                      # SentenceSplitter, AnswerText, VoiceRanker
│   ├── PipServices/                  # Platform-neutral async actors & network/AI clients (Swift 6)
│   │   ├── Audio/                    # SileroVAD, WakeWordDetector
│   │   ├── Companion/                # PipCompanionServer (mDNS + E2EE WebSocket RPC protocol)
│   │   ├── LLM/                      # GeminiClient (Interactions/FC/Grounding), IntentEngine
│   │   ├── Location/                 # LocationService (OS -> IP -> Manual fallback)
│   │   ├── Net/                      # NetworkWatcher
│   │   ├── Speech/                   # STTActor (WhisperEngine + LanguageCheck)
│   │   ├── Telemetry/                # PipLog (rotating actor), LatencyMetrics (latency.jsonl)
│   │   ├── TTS/                      # TTSRouter, GeminiNeuralTTSEngine, LocalNeuralTTSEngine
│   │   └── Weather/                  # WeatherService (Open-Meteo + geocoding)
│   ├── PipPlatformMac/               # macOS hardware & OS driver implementations (Swift 6)
│   │   ├── Audio/                    # AudioPipelineEngine (AVAudioEngine + VoiceProcessingIO AEC)
│   │   ├── Automation/               # AccessibilityActor, MacAutomationDriver, TextInjector, StopWatcher, EscHotkey
│   │   ├── Capture/                  # ScreenCapturer (ScreenCaptureKit)
│   │   ├── Hotkey/                   # HotkeyManager (Carbon RegisterEventHotKey)
│   │   ├── Location/                 # CoreLocationProvider
│   │   ├── Permissions/              # PermissionsManager (Mic, Screen, AX, InputMon, Location, Automation)
│   │   ├── Security/                 # KeychainSecretStore
│   │   └── TTS/                      # SystemTTSEngine (AVSpeechSynthesizer)
│   ├── PipUI/                        # SwiftUI / AppKit presentation layer (Swift 6, @MainActor)
│   │   ├── ControlCenter/            # ControlCenterWindow + Overview, Permissions, Voice, AI, Appearance, Diagnostics panes
│   │   ├── MenuBar/                  # StatusBarController
│   │   └── OutputPanel/              # OutputPanelController (stationary anchored HUD), ApprovalPanelController
│   ├── Pip/                          # Thin macOS executable entry point (main.swift, AppDelegate, PipCoordinator, DiagnosticsRunner)
│   ├── PipChecks/                    # Fast deterministic logic & contract test runner (`swift run PipChecks`)
│   └── pipctl/                       # Headless developer CLI for STT, routing, weather, TTS, and profiling
├── protocol/                         # Cross-platform PipProtocol JSON/WebSocket schemas (shared by macOS/Windows/iOS/Android)
├── apps/
│   ├── windows/                      # Windows desktop host (WinUI 3 / Tauri + WASAPI/WGC/UIA/SendInput)
│   ├── ios/                          # iOS SwiftUI standalone + desktop companion app (imports PipCore + PipServices)
│   └── android/                      # Android Kotlin/Compose standalone + desktop companion app
├── scripts/
│   ├── build-app.sh                  # macOS .app bundle + framework embedding + signing
│   ├── package-macos.sh              # macOS notarized .dmg builder
│   ├── package-windows.ps1           # Windows MSIX / Inno Setup packager
│   └── make-signing-cert.sh          # Local dev signing identity helper
└── docs/                             # Specs, ADRs, latency/accuracy measurements, design assets
```

---

## 2. Architecture & Modularity Rules

1. **Strict Dependency Direction:**
   - `PipCore` imports **only** `Foundation` (and `CoreGraphics` geometry where needed). Never import `AppKit`, `UIKit`, `AVFoundation`, `Carbon`, `ApplicationServices`, or `ScreenCaptureKit` into `PipCore`.
   - `PipServices` depends on `PipCore` and platform-neutral protocols — never on `PipUI` or `AppKit`.
   - `PipPlatformMac` implements `PipCore` / `PipServices` driver protocols for macOS.
   - `PipUI` observes state from `PipCoordinator` / ViewModels — never calls `CGEvent`, `AXUIElement`, `SecItem*`, or `URLSession` directly.
2. **No God Objects:**
   - `AppDelegate` handles OS app lifecycle only (<150 LOC). All turn orchestration lives in `PipCoordinator`.
   - Keep individual source files focused (<350 LOC). Extract new features into cohesive files under their module.
3. **Every Logic Change Must Be Testable Headless:**
   - Place parsing, state transitions, coordinate math, policy decisions, ranking, and formatting in `PipCore` with deterministic checks in `PipChecks`.

---

## 3. Coding Conventions

- **Language Mode:** All Swift targets compile under **Swift 6 language mode** (`.swiftLanguageMode(.v6)`). Never downgrade a target to Swift 5 to silence concurrency warnings.
- **No Force Unwraps in Production Paths:** Never use `!` on `URL(string:)`, JSON dictionary casts, or optional array elements in runtime code. Return typed `Error`s or `nil`.
- **Typed Models Over Raw Dictionaries:** Prefer `Codable` structs over untyped `[String: Any]` + `JSONSerialization` for all API requests, tool arguments, and RPC messages.
- **Explicit Error Propagation & User-Friendly Messages:** Internal logs capture structured error codes (`error.code`, HTTP status, duration ms); UI surfaces short, actionable user text.
- **Clean Lifecycles (`deinit`):** Any type registering OS handles (`EventHotKeyRef`, `EventHandlerRef`, `NSEvent` monitors, `NWPathMonitor`, audio taps, `FileHandle`) MUST guarantee cleanup on stop AND in `deinit`.

---

## 4. Thread-Safety, Realtime Audio & IPC Rules

1. **`@MainActor` Is Strictly for UI & Coordination Only:**
   - **NEVER** execute synchronous `AXUIElement*`, `CGWindowListCopyWindowInfo`, `SecItemCopyMatching`, `AVAudioEngine.start()`, `AVSpeechSynthesisVoice.speechVoices()`, file I/O, or clipboard bulk-reads on `@MainActor`.
   - Offload Accessibility IPC to `AccessibilityActor` (bounded `<= 400 ms` timeout) and Keychain / file I/O to async actors.
2. **Realtime Audio Tap Invariants:**
   - Inside `AVAudioEngine` / CoreAudio / WASAPI tap callbacks: **ZERO** heap allocations (`[Float]` appends, `AVAudioPCMBuffer` allocations), **ZERO** `NSLock` / mutex acquisitions, **ZERO** logging, and **ZERO** Swift `Task` creation.
   - Write samples exclusively into a pre-allocated lock-free `SPSCRingBuffer`; consume on a dedicated background audio thread.
   - Always observe `AVAudioEngineConfigurationChange` and cleanly rebuild audio taps on device changes.
3. **No Blocking Locks Inside Swift Concurrency:**
   - Never hold `NSLock` / `OSAllocatedUnfairLock` across blocking C/Metal inference (`whisper_full`, ONNX inference) or `await` points. Run Whisper/ONNX on a dedicated serial actor/executor (`DispatchSerialQueue`).
4. **Monotonic Turn & Generation IDs (Prevent Stale Callback Races):**
   - Every user turn gets a monotonic `turnID: UInt64`; every TTS/audio session gets a `generation: UInt64`.
   - Async callbacks (STT completion, `AVSpeechSynthesizerDelegate`, network streams, timers) MUST verify their captured ID still matches the active ID on `@MainActor` before mutating state, updating UI, or speaking.
   - Always cancel prior speculative tasks (`captureTask`, `prewarmTask`, `answerTask`, `sttTask`) before starting a new turn.
5. **No `@unchecked Sendable` Without Documented Synchronization Proof:**
   - Every `@unchecked Sendable` type requires a doc comment explaining the exact lock/queue protecting every stored property. Prefer `actor` or immutable `Sendable` structs.
6. **Non-Activating HUD Discipline:**
   - The stationary Output Panel (`OutputPanelController`) must NEVER steal key focus from the user's active application (`canBecomeKey == false` unless the user explicitly clicks an interactive input inside it).

---

## 5. Security, Privacy & Execution Safety Rules

1. **Capability-Scoped Network Policy:**
   - Every outbound HTTP/WebSocket request MUST pass `NetworkPolicy.isAllowed(_:internetAllowed:enabledCapabilities:)`.
   - When `allowInternet == false`, **zero** non-loopback network traffic is permitted.
   - Refuse all HTTP redirects (`willPerformHTTPRedirection -> nil`) on authenticated requests so API keys can never leak cross-origin.
2. **Secrets Management:**
   - API keys live exclusively in the OS credential store (macOS Keychain / Windows Credential Manager).
   - Never write keys, headers, passwords, typed user text, or screenshots to `pip.log`, `UserDefaults`, crash reports, or disk outside explicit Debug Mode (and keys are NEVER logged even in Debug Mode).
3. **Hard-Enforced Execution Safety Tiers (In Code, Never Prompt-Only):**
   - **Tier 0 (Read-Only):** Weather, location, search, screen/AX inspection -> direct execution.
   - **Tier 1 (Safe Reversible):** Open app/URL, media/volume, direct text injection into verified non-password fields -> direct execution.
   - **Tier 2 (Multi-Step UI Automation):** Autonomous execution with visible step progress and armed `Esc`/user-takeover kill-switch (configurable upfront confirm in Control Center).
   - **Tier 3 (Irreversible / Sensitive):** Sending messages/emails, deleting/trashing, submitting forms/payments, quitting apps, risky shortcuts (`⌘Q`, `⌘W`, `⌘⌫`, etc.), and **any password field (`AXSecureTextField`)** -> **always hard-gated or blocked in Swift/native code** regardless of LLM instructions.
4. **Clipboard Safety:**
   - Whenever clipboard-paste injection is used, cap snapshot size (`<= 10 MB`), tag `NSPasteboard.general.changeCount`, and restore the previous clipboard ONLY if `changeCount` is unchanged after paste settles.

---

## 6. Verification Commands

Run these checks before considering any task complete:

```bash
# 1. Compile all Swift targets cleanly under Swift 6 strict concurrency
swift build -c debug

# 2. Run the full deterministic unit/contract suite (must exit 0 with 0 failures)
swift run PipChecks

# 3. Verify release build + standalone macOS .app bundle & signature
./scripts/build-app.sh

# 4. Headless engine smoke tests (when modifying STT, routing, weather, or TTS)
swift run pipctl voices
swift run pipctl stt <path/to/clip.wav>
swift run pipctl route "What is the weather?" "Click the Export button"

# 5. Live integration gates (only when explicitly requested / modifying Gemini or Automation)
open -n build/Pip.app --args --gemini-selftest
open -n build/Pip.app --args --control-selftest
open -n build/Pip.app --args --control-probe
```

### Definition of Done for Every PR / Phase
- [ ] Zero Swift 6 concurrency warnings or errors (`swift build`).
- [ ] All existing + new checks in `PipChecks` pass (`0 failed`).
- [ ] No new external host added without updating `NetworkPolicy` and Control Center Privacy view.
- [ ] No blocking IPC, file I/O, or locks introduced on `@MainActor` or realtime audio threads.
- [ ] Manual smoke verification documented in `walkthrough.md` for any UI, audio, or OS automation change.
