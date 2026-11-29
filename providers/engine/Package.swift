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
    ],
    targets: [
        .executableTarget(
            name: "Engine",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")]
        ),
    ]
)
