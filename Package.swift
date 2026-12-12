// swift-tools-version:6.0
// Pip: builds with the Command Line Tools alone (`swift build`, `swift run PipChecks`).
// scripts/build-app.sh wraps the Pip executable into build/Pip.app.
import PackageDescription

// `pkg-config` isn't installed on the build machine (whisper.pc exists but the
// tool to read it doesn't), so CWhisper points at Homebrew's paths directly
// instead of relying on pkgConfig. If Homebrew ever moves off /opt/homebrew
// (e.g. an Intel Mac, prefix /usr/local), change this and Sources/CWhisper/module.modulemap.
let homebrewLib = "/opt/homebrew/lib"

let package = Package(
    name: "Pip",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PipCore", targets: ["PipCore"]),
        .library(name: "PipEngine", targets: ["PipEngine"]),
        .executable(name: "Pip", targets: ["Pip"]),
        .executable(name: "PipChecks", targets: ["PipChecks"]),
        .executable(name: "pipctl", targets: ["pipctl"]),
    ],
    targets: [
        // Pure logic, no hardware. Swift 6 language mode.
        .target(name: "PipCore"),
        // Thin system-library wrapper around Homebrew's libwhisper (whisper.cpp 1.9.6).
        .systemLibrary(name: "CWhisper"),
        // Audio, whisper, capture, Ollama client, TTS, logging.
        .target(
            name: "PipEngine",
            dependencies: ["PipCore", "CWhisper"],
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ],
            linkerSettings: [.unsafeFlags(["-L\(homebrewLib)"])]
        ),
        // The menu-bar app.
        .executableTarget(
            name: "Pip",
            dependencies: ["PipEngine"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Assertion runner (swift test needs Xcode; see PLAN.md R13).
        .executableTarget(
            name: "PipChecks",
            dependencies: ["PipEngine"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Headless CLI for testing PipEngine from the command line.
        .executableTarget(
            name: "pipctl",
            dependencies: ["PipEngine"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
