// swift-tools-version:6.0
// Pip: 100% Swift 6 strict concurrency modular workspace.
// Builds with Command Line Tools alone (`swift build`, `swift run PipChecks`).
// `scripts/build-app.sh` wraps Pip into standalone `build/Pip.app` with embedded dylibs.
import Foundation
import PackageDescription

// Resolve Homebrew / bundled whisper lib prefix dynamically (env override -> ARM64 Homebrew -> Intel Homebrew).
let whisperPrefix: String = {
    if let env = ProcessInfo.processInfo.environment["WHISPER_PREFIX"], !env.isEmpty {
        return env
    }
    let fm = FileManager.default
    if fm.fileExists(atPath: "/opt/homebrew/lib/libwhisper.dylib") {
        return "/opt/homebrew"
    }
    if fm.fileExists(atPath: "/usr/local/lib/libwhisper.dylib") {
        return "/usr/local"
    }
    return "/opt/homebrew"
}()

let homebrewLib = "\(whisperPrefix)/lib"

let package = Package(
    name: "Pip",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PipCore", targets: ["PipCore"]),
        .library(name: "PipServices", targets: ["PipServices"]),
        .library(name: "PipPlatformMac", targets: ["PipPlatformMac"]),
        .library(name: "PipUI", targets: ["PipUI"]),
        .library(name: "PipEngine", targets: ["PipEngine"]),
        .executable(name: "Pip", targets: ["Pip"]),
        .executable(name: "PipChecks", targets: ["PipChecks"]),
        .executable(name: "pipctl", targets: ["pipctl"]),
    ],
    targets: [
        // Portable C11 atomics for lock-free realtime audio ring buffers.
        .target(name: "CPipAtomics"),

        // Pure portable domain logic — zero AppKit/AVFoundation/Carbon/AX imports. Swift 6.
        .target(
            name: "PipCore",
            dependencies: ["CPipAtomics"]
        ),

        // System-library bridge around libwhisper + libggml (whisper.cpp).
        .systemLibrary(name: "CWhisper"),

        // Platform-neutral async services (Gemini FC/Neural TTS, Ollama, Weather, Location, VAD/Whisper, WakeWord, Companion RPC, Rotating Logs). Swift 6.
        .target(
            name: "PipServices",
            dependencies: ["PipCore", "CWhisper"],
            linkerSettings: [.unsafeFlags(["-L\(homebrewLib)"])]
        ),

        // macOS hardware & OS driver layer (CoreAudio/AEC, ScreenCaptureKit, AccessibilityActor, TextInjector, MacAutomationDriver, CoreLocation, Keychain, SystemTTS). Swift 6.
        .target(
            name: "PipPlatformMac",
            dependencies: ["PipCore", "PipServices"]
        ),

        // Compatibility umbrella re-exporting PipCore + PipServices + PipPlatformMac. Swift 6.
        .target(
            name: "PipEngine",
            dependencies: ["PipCore", "PipServices", "PipPlatformMac"]
        ),

        // Standalone Control Center Desktop UI + Stationary Anchored Output Panel + Approval Panel. Swift 6.
        .target(
            name: "PipUI",
            dependencies: ["PipCore", "PipServices", "PipPlatformMac"]
        ),

        // Thin macOS executable shell (AppDelegate, PipCoordinator, DiagnosticsRunner). Swift 6.
        .executableTarget(
            name: "Pip",
            dependencies: ["PipCore", "PipServices", "PipPlatformMac", "PipEngine", "PipUI"]
        ),

        // Fast deterministic logic & contract verification suite (`swift run PipChecks`). Swift 6.
        .executableTarget(
            name: "PipChecks",
            dependencies: ["PipCore", "PipServices", "PipPlatformMac", "PipEngine", "PipUI"]
        ),

        // Headless developer CLI (`swift run pipctl ...`). Swift 6.
        .executableTarget(
            name: "pipctl",
            dependencies: ["PipCore", "PipServices", "PipPlatformMac", "PipEngine"]
        ),
    ]
)
