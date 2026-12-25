import Foundation
#if canImport(ZoneCoreVoice)
import ZoneCoreVoice
#endif

/// An audio-session setup Standby may hold (docs/voice/STANDBY.md, section 5). Data, not code paths: the types name
/// only what leaves his other audio alone (P5), so a recipe with a chat mode, the headset's call microphone or ducking
/// cannot be written down and cannot arrive from the Mac.
struct StandbyRecipe: Codable, Equatable, Sendable {
    enum Category: String, Codable, Sendable { case playAndRecord }
    enum Mode: String, Codable, Sendable { case standard = "default" }
    enum Option: String, Codable, Sendable {
        case mixWithOthers, defaultToSpeaker, allowBluetoothA2DP
        /// iOS 26 and later. iOS ignores it on headphones that cannot do it.
        case bluetoothHighQualityRecording
    }
    enum Microphone: String, Codable, Sendable {
        case builtIn
        /// The AirPods when they can record in high quality, otherwise the iPhone's own. Never their call mode.
        case airPods
    }

    let id: String
    let category: Category
    let mode: Mode
    let options: [Option]
    let microphone: Microphone

    /// The default: no lasting change on the iPhone's speaker in the owner's ear test (2026-12-24).
    static let parMix = Self(id: "par_mix", category: .playAndRecord, mode: .standard,
                             options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP], microphone: .builtIn)
    static let parMixHQ = Self(id: "par_mix_hq", category: .playAndRecord, mode: .standard,
                               options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP, .bluetoothHighQualityRecording],
                               microphone: .airPods)
    static let all = [parMix, parMixHQ]

    static func named(_ id: String?) -> Self? { all.first { $0.id == id } }
}

/// The session writes that arm a recipe, in order. No preferred sample rate and no preferred IO buffer (P5).
enum StandbySessionPlan {
    enum Call: CaseIterable, Sendable {
        case setCategory
        /// Without it the phone loses haptics and key clicks while the microphone is held (P6).
        case allowHaptics
        case preferMicrophone
        case activate

        /// P1 and P2: iOS refuses these from the background, and a refused `setCategory` costs the session.
        var needsForeground: Bool { self == .setCategory || self == .activate }
        /// The others may fail and Standby still holds a microphone.
        var isRequired: Bool { needsForeground }
    }

    /// `categoryDiffers`: category, mode or options are not already the recipe's (P2). The microphone is asked for
    /// before activation, so the route does not move twice, and again after it, when iOS lists every input.
    static func arm(categoryDiffers: Bool) -> [Call] {
        (categoryDiffers ? [.setCategory] : []) + [.allowHaptics, .preferMicrophone, .activate, .preferMicrophone]
    }
}

/// Counts what the tap delivers and says when the input has stalled: no buffer for 2 s, or only exact zeros for 5 s,
/// which iOS hands out with no error when it mutes an app's microphone (P8).
struct StandbyMeter: Equatable, Sendable {
    static let zeroSeconds = 5.0

    private(set) var buffers = 0
    private(set) var zeroBuffers = 0
    private var zeroRun = 0.0
    private var lastBuffer = 0.0

    /// A new input starts now. The totals go on.
    mutating func started(at now: Double) { (zeroRun, lastBuffer) = (0, now) }

    mutating func took(seconds: Double, silent: Bool, at now: Double) {
        buffers += 1
        lastBuffer = now
        zeroRun = silent ? zeroRun + seconds : 0
        if silent { zeroBuffers += 1 }
    }

    func stalled(at now: Double) -> Bool {
        // Tap buffers are tenths of a second, so their sum can miss 5 s by a rounding error.
        zeroRun >= Self.zeroSeconds - 0.001 || InterruptionPolicy.inputStalled(lastBufferAge: now - lastBuffer)
    }
}
