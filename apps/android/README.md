# Pip Android Client & Desktop Companion (`apps/android`)

Native Kotlin + Jetpack Compose app adhering to `protocol/pip-protocol.v1.json`.

## Dual-Mode Operation
1. **Standalone Mobile Assistant:** Uses Android `AudioRecord` + `AcousticEchoCanceler`, `FusedLocationProviderClient` -> `ipwho.is` fallback -> Open-Meteo weather, Gemini Function Calling & Google Search grounding, and streaming 24 kHz PCM playback via `AudioTrack` (`gemini-3.8-flash-lite-tts`).
2. **Desktop Remote Companion:** Uses Android `NsdManager` (`_pip-companion._tcp`) + OkHttp WebSocket client paired via QR code (`pip://pair?v=1&...`) to control macOS/Windows Pip hands-free, inspect output, approve Tier 3 actions, and trigger Emergency Stop.
