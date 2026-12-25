// swift-tools-version: 6.0
import PackageDescription

// run-app.sh stages this manifest and fresh app sources in the results directory.
let package = Package(
    name: "WakeAppProbe",
    platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/FluidInference/FluidAudio", exact: "0.17.7")],
    targets: [.executableTarget(name: "WakeAppProbe", dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
                                swiftSettings: [.swiftLanguageMode(.v5), .define("HM_WAKE_PROBE")])]
)
