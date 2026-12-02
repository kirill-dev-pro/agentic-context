// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "agentic-context",
    platforms: [.macOS("15.0")],
    dependencies: [
        // WhisperKit: Whisper on Core ML (the same models MacWhisper installs).
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", exact: "1.1.1"),
    ],
    targets: [
        .executableTarget(
            name: "AgenticContext",
            dependencies: [.product(name: "WhisperKit", package: "argmax-oss-swift")],
            path: "Sources/AgenticContext"
        ),
    ]
)
