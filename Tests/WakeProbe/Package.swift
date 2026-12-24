// swift-tools-version: 6.0
import PackageDescription

// A Mac-only probe, not part of the app or its test runs: it measures ways of turning a 16 kHz microphone stream into
// "the wake phrase was just said". See run.sh. WakeCore is meant to move into the app, so it depends on nothing.
let package = Package(
    name: "WakeProbe",
    platforms: [.macOS(.v14)],
    products: [.library(name: "WakeCore", targets: ["WakeCore"])],
    dependencies: [
        // The version the app pins (App/project.yml).
        .package(url: "https://github.com/FluidInference/FluidAudio", exact: "0.17.7")
    ],
    targets: [
        .target(name: "WakeCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(
            name: "WakeProbe",
            dependencies: ["WakeCore", .product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "WakeCoreTests", dependencies: ["WakeCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
