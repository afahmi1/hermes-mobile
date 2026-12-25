import Foundation

struct WakeTuning: Codable, Equatable, Sendable {
    var threshold: Float = -0.4
    var firstLook: Double = 1
    var lookEvery: Double = 0.5
    var stopAfter: Double = 3
    var tailEvery: Double = 2
    var cooldown: Double = 2
    var leadMs: Int = 200
    var gateOpen: Float = 0.5
    var gateClose: Float = 0.35
    var quietFrames: Int = 3
    var prerollFrames: Int = 2
    var windowSeconds: Double = 3

    static let standard = Self()

    func clamped() -> Self {
        let base = Self.standard
        func finite<T: BinaryFloatingPoint>(_ value: T, _ low: T, _ high: T, _ fallback: T) -> T {
            value.isFinite ? min(high, max(low, value)) : fallback
        }
        // The last three knobs are local only. Keep working memory bounded even with hand-edited settings.
        return Self(threshold: finite(threshold, -2, 0, base.threshold), firstLook: finite(firstLook, 0.5, 2, base.firstLook),
                    lookEvery: finite(lookEvery, 0.25, 2, base.lookEvery), stopAfter: finite(stopAfter, 1, 10, base.stopAfter),
                    tailEvery: tailEvery == 0 ? 0 : finite(tailEvery, 1, 10, base.tailEvery),
                    cooldown: finite(cooldown, 0.5, 10, base.cooldown), leadMs: min(500, max(0, leadMs)),
                    gateOpen: finite(gateOpen, 0.1, 0.95, base.gateOpen), gateClose: finite(gateClose, 0.05, 0.9, base.gateClose),
                    quietFrames: min(16, max(1, quietFrames)), prerollFrames: min(8, max(0, prerollFrames)),
                    windowSeconds: finite(windowSeconds, 0.5, 3, base.windowSeconds))
    }
}

struct WakePhraseSet: Codable, Equatable, Sendable {
    var phrase: String
    var variants: [String]
}

struct WakeEvent: Equatable, Sendable {
    var score: Float
    var phraseEnd: Int64
    var variant: Int
    var look: Int
    var lookMs: Int
}

struct WakeStats: Equatable, Sendable {
    var fedSeconds: Double = 0
    var gateOpenSeconds: Double = 0
    var looks: Int = 0
    var lookMsP50: Int = 0
    var lookMsP90: Int = 0
    var wakes: Int = 0
    /// Looks whose inference threw. A count, never text.
    var failures: Int = 0
}

/// Counts what the models could not do. A gate that fails lets no look begin, and a dead gate must not pass for a quiet
/// room: every second of sound it could not judge counts as a failed look.
struct WakeFailures: Equatable, Sendable {
    /// Frames of 256 ms: the second after which a look would have been due.
    static let framesPerLook = 4

    private(set) var count = 0
    private var lookFailed = false
    /// Frames in a row the gate could not judge.
    private var unheard = 0

    /// What failed last has not worked since. Such models are loaded anew before they are used again.
    var broken: Bool { lookFailed || unheard >= Self.framesPerLook }

    mutating func look(ok: Bool) {
        lookFailed = !ok
        if !ok { count += 1 }
    }

    mutating func gate(ok: Bool) {
        unheard = ok ? 0 : unheard + 1
        if !ok, unheard % Self.framesPerLook == 0 { count += 1 }
    }

    /// Counts from nothing again. The models are still the same ones.
    mutating func reset() { count = 0 }
}

protocol WakeDetecting: Sendable {
    func prepare(_ phrases: WakePhraseSet, tuning: WakeTuning) async throws
    func feed(_ samples: [Float]) async -> WakeEvent?
    func reset() async
    func stats() async -> WakeStats
}

/// Replays sample-indexed events, without a model or a timer. Reset rewinds the script for another run.
actor ScriptedWakeDetector: WakeDetecting {
    private let events: [WakeEvent]
    private var next = 0
    private var fed: Int64 = 0

    init(events: [WakeEvent] = []) { self.events = events.sorted { $0.phraseEnd < $1.phraseEnd } }

    func prepare(_ phrases: WakePhraseSet, tuning: WakeTuning) async throws { await reset() }

    func feed(_ samples: [Float]) async -> WakeEvent? {
        fed += Int64(samples.count)
        guard !samples.isEmpty, next < events.count, events[next].phraseEnd <= fed else { return nil }
        defer { next += 1 }
        return events[next]
    }

    func reset() async { fed = 0; next = 0 }

    func stats() async -> WakeStats {
        WakeStats(fedSeconds: Double(fed) / 16_000, looks: next == 0 ? 0 : events[next - 1].look, wakes: next)
    }
}
