# Pip Windows Desktop Host (`apps/windows`)

Implements the exact same capabilities and `protocol/pip-protocol.v1.json` contract as `PipPlatformMac` + `PipUI` on Windows 10/11:

| Subsystem | macOS Driver (`PipPlatformMac`) | Windows Driver (`apps/windows`) |
|---|---|---|
| Audio + AEC | `AVAudioEngine` + `VoiceProcessingIO` + `SPSCRingBuffer` | WASAPI Capture + WebRTC AEC3 + lock-free ring buffer |
| Wake-Word & STT | `SileroVAD` + `whisper.cpp` + `WakeWordDetector` | `whisper.cpp` (CUDA/Vulkan/CPU) + `openWakeWord` ONNX |
| Screen Capture | `ScreenCaptureKit` | `Windows.Graphics.Capture` (`GraphicsCaptureItem`) |
| Semantic UI Tree | `AccessibilityActor` (`AXUIElement`) | COM `IUIAutomation` (`UIAutomationClient`) |
| Input Injection | `CGEvent` (`eventMarker`) + `TextInjector` | Win32 `SendInput` (`dwExtraInfo` marker) + `ValuePattern` / `Clipboard` |
| Hotkey & Stop | Carbon `RegisterEventHotKey` + `StopWatcher` | Win32 `RegisterHotKey` + `WH_KEYBOARD_LL` / `WH_MOUSE_LL` |
| Geolocation & Weather | `CoreLocation` -> `ipwho.is` -> Open-Meteo | `Windows.Devices.Geolocation` -> `ipwho.is` -> Open-Meteo |
| Output HUD & Control Center | SwiftUI `NonActivatingInteractivePanel` + `NavigationSplitView` | WinUI 3 (`WS_EX_NOACTIVATE` anchored HUD + Tray Control Center) |
| Packaging | `scripts/package-macos.sh` (`.app` / `.dmg`) | `scripts/package-windows.ps1` (`.msix` / Inno Setup) |
