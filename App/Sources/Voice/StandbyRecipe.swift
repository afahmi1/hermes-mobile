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
    }
    enum Microphone: String, Codable, Sendable { case builtIn }

    let id: String
    let category: Category
    let mode: Mode
    let options: [Option]
    let microphone: Microphone

    /// The default: no lasting change on the iPhone's speaker in the owner's ear test (2026-12-24).
    static let parMix = Self(id: "par_mix", category: .playAndRecord, mode: .standard,
                             options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP], microphone: .builtIn)
    static let all = [parMix]

    /// Nil for a name this build does not know, `par_mix_hq` of the builds before it included.
    static func named(_ id: String?) -> Self? { all.first { $0.id == id } }
}

/// The session writes that arm a recipe, in order. No preferred sample rate and no preferred IO buffer (P5).
enum StandbySessionPlan {
    enum Call: CaseIterable, Sendable {
        case setCategory
        /// Without it the phone loses haptics and key clicks while the microphone is held (P6).
        case allowHaptics
        /// A call that rings as a banner, and other alerts, then leave the microphone alone. A call he takes still gets it, and so
        /// does one that fills the screen while it rings. It is a wish about interruptions and changes nothing he can hear.
        case refuseAlerts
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
        (categoryDiffers ? [.setCategory] : []) + [.allowHaptics, .refuseAlerts, .preferMicrophone, .activate, .preferMicrophone]
    }
}

/// One try to get the microphone back after an interruption (P4): which call comes next. The driver makes the calls and the
/// host tests read them, so the order has one home.
struct StandbyResumePlan: Equatable, Sendable {
    enum Order: String, CaseIterable, Sendable {
        /// The interruption has made the session inactive, so it is activated before an engine starts on it.
        case activateFirst = "activate_first"
        /// Build 101's order, to compare with on his phone: an engine on the session as it is, the activation only when that
        /// fails, then a second engine.
        case engineFirst = "engine_first"
    }
    enum Deactivation: String, CaseIterable, Sendable { case never, afterFailedStart = "after_failed_start" }
    enum Call: String, CaseIterable, Sendable { case activate, start, deactivate }

    static let startsAllowed = 1...6

    var order = Order.activateFirst
    /// How many tries of one interruption may end with an active session and an engine that does not start, while the app is
    /// not active. Developers report that iOS then refuses every later start until the app is opened.
    var starts = 3
    var deactivation = Deactivation.never

    /// Nil when the try is over. `more`: another try follows if the engine does not start.
    func next(after calls: [StandbyTry.Call], more: Bool) -> Call? {
        guard let last = calls.last else { return order == .activateFirst ? .activate : .start }
        switch (last.call, last.fault == nil) {
        case (.activate, true): return .start
        case (.start, false) where !calls.contains { $0.call == .activate }: return .activate
        case (.start, false) where more && deactivation == .afterFailedStart: return .deactivate
        default: return nil
        }
    }

    /// Makes the calls, one after the other. `perform` answers with what went wrong. `now` is in milliseconds.
    func run(more: Bool, now: () -> Int, perform: (Call) -> StandbyFault?) -> StandbyTry {
        var done = StandbyTry()
        while let call = next(after: done.calls, more: more) {
            let from = now(), fault = perform(call)
            done.calls.append(StandbyTry.Call(call: call, fault: fault, ms: now() - from))
        }
        return done
    }
}

/// What one try did: every call in its order, how it ended and how long it took.
struct StandbyTry: Equatable, Sendable {
    struct Call: Equatable, Sendable {
        let call: StandbyResumePlan.Call
        var fault: StandbyFault?
        var ms = 0
    }

    var calls: [Call] = []
    /// No call was made, because none could work: the session has lost its category (P2).
    var hopeless: StandbyFault?

    /// Giving the session back between two tries decides nothing.
    private var last: Call? { calls.last { $0.call != .deactivate } }
    var fault: StandbyFault? { hopeless ?? last?.fault }

    /// `starts`: how many tries may end without an engine (`StandbyResumePlan.starts`).
    func end(of starts: Int) -> StandbyEvent.Resume {
        guard let fault else { return .ok }
        if hopeless != nil { return .hopeless }
        return last?.call == .activate ? .refused(held: fault.isHeld) : .notStarted(of: starts)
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
