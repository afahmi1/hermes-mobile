// swift-tools-version: 6.0
import PackageDescription

// A Mac-only probe, not part of the app or its test runs: it feeds the app's recognizer model synthetic speech and
// prints when FluidAudio's end-of-utterance callback fires. See run.sh and docs/voice/app.md ("End of utterance").
let package = Package(
    name: "EouProbe",
    platforms: [.macOS(.v14)],
    dependencies: [
        // The version the app pins (App/project.yml).
        .package(url: "https://github.com/FluidInference/FluidAudio", exact: "0.17.7")
    ],
    targets: [
        .executableTarget(
            name: "EouProbe",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
