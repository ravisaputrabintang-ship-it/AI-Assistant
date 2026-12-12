// swift-tools-version:6.0
// Pip: builds with the Command Line Tools alone (`swift build`, `swift run PipChecks`).
// scripts/build-app.sh wraps the Pip executable into build/Pip.app.
import PackageDescription

let package = Package(
    name: "Pip",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PipCore", targets: ["PipCore"]),
        .library(name: "PipEngine", targets: ["PipEngine"]),
        .executable(name: "Pip", targets: ["Pip"]),
        .executable(name: "PipChecks", targets: ["PipChecks"]),
    ],
    targets: [
        // Pure logic, no hardware. Swift 6 language mode.
        .target(name: "PipCore"),
        // Audio, whisper, capture, Ollama client, TTS, logging.
        .target(
            name: "PipEngine",
            dependencies: ["PipCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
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
    ]
)
