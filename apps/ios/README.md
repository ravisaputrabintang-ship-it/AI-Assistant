# Pip iOS Client & Desktop Companion (`apps/ios`)

Directly imports **`PipCore`** and **`PipServices`** from the root Swift Package (`Package.swift`), providing zero code duplication for LLM tool-calling, Gemini 3.8 Flash-Lite Neural TTS, Open-Meteo weather, `LocationService`, `ExecutionPolicy`, and `CompanionRPCMessage`.

## Dual-Mode Operation
1. **Standalone Mobile Assistant:** Uses `AVAudioSession` (`.playAndRecord`, `.voiceChat` AEC), `CoreLocation`, camera vision, streaming Gemini Neural TTS, and live weather directly on iPhone/iPad.
2. **Desktop Remote Companion:** Discovers paired Mac/Windows hosts via Bonjour (`NWBrowser` for `_pip-companion._tcp`) after scanning the pairing QR URI from Desktop Control Center (`pip://pair?v=1&...`). Streams commands/voice transcripts to desktop Pip, displays live answers, and handles Tier 3 confirmation / Emergency Stop taps remotely.
