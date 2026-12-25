// swift-tools-version: 5.9
// A small part of ZoneCore (Zone, MIT) for Prometheus voice mode, and AudioEngineGuard, which is our own. See VENDORED.md.
import PackageDescription

let package = Package(
    name: "ZoneCoreVoice",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "ZoneCoreVoice", targets: ["ZoneCoreVoice", "AudioEngineGuard"]),
    ],
    targets: [
        .target(name: "ZoneCoreVoice", path: "Sources/ZoneCoreVoice"),
        .target(name: "AudioEngineGuard", path: "Sources/AudioEngineGuard", linkerSettings: [.linkedFramework("AVFAudio")]),
    ],
    swiftLanguageVersions: [.v5]
)
