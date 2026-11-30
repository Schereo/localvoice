// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LocalVoiceEngine",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "localvoice-engine", targets: ["Engine"])],
    dependencies: [
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            exact: "0.18.4",
            traits: []
        ),
        // Only the Qwen3ASR product (MLX backend) is used. The manifest also declares the
        // CSpeechCore binary target, which SwiftPM fetches and verifies but never links here.
        .package(url: "https://github.com/soniqo/speech-swift", exact: "0.0.30"),
    ],
    targets: [
        .executableTarget(
            name: "Engine",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "Qwen3ASR", package: "speech-swift"),
                "CWhisper",
            ]
        ),
        // whisper.cpp is not a Swift package: scripts/build-engine.sh builds the pinned
        // release with CMake (Metal, its shader library embedded) and points swift build
        // at the headers and static libraries.
        .systemLibrary(name: "CWhisper", path: "Sources/CWhisper"),
    ]
)
