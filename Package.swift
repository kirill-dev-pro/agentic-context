// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "agentic-context",
    platforms: [.macOS("15.0")],
    dependencies: [
        // WhisperKit: Whisper on Core ML (the same models MacWhisper installs).
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", exact: "1.1.1"),
        // FluidAudio: NVIDIA's Parakeet on Core ML. Speech-to-text only: no text-to-speech,
        // no diarization, no text normalizer binary (its traits off).
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5", traits: []),
    ],
    targets: [
        .executableTarget(
            name: "AgenticContext",
            dependencies: [
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/AgenticContext",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
