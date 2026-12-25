import Foundation

/// Audio port types as the diagnostics name them. Never a device's own name.
enum StandbyPort: String, CaseIterable, Sendable {
    case speaker, receiver, headphones, btA2DP = "bt_a2dp", btHFP = "bt_hfp", btLE = "bt_le", airplay, carplay, usb, hdmi, line
    case micBuiltIn = "mic_builtin", micHeadset = "mic_headset", micBluetooth = "mic_bt", other
}

/// A call that failed, by number. Core Audio's codes are often four letters packed into one ('!int', '!rec').
struct StandbyFault: Error, Equatable, Sendable {
    enum Site: String, CaseIterable, Sendable { case arm, engine, resume, detector, conversation, play }

    let code: Int

    init(code: Int) { self.code = code }
    init(_ error: Error) { code = (error as? StandbyFault)?.code ?? (error as NSError).code }
    private init(_ letters: StaticString) { code = letters.withUTF8Buffer { $0.reduce(0) { $0 << 8 | Int($1) } } }

    /// Our own findings, spelled like the system's so they read the same in the log.
    static let notActive = Self("nact")
    static let noInput = Self("noin")
    static let noBuffers = Self("nobf")
    /// The session no longer has the category Standby gave it, and only the foreground may set it again (P2).
    static let categoryLost = Self("catl")
    /// The engine raised an Objective-C exception.
    static let raised = Self("excp")
    /// Looks of the wake detector failed, or it has stopped answering.
    static let looksFailed = Self("look")
    static let noAnswer = Self("hang")
    /// The chat to talk in could not be made ready, so no conversation began.
    static let chatNotReady = Self("nrdy")

    /// '!pri': something with a better claim, like a call, still has the microphone.
    var isHeld: Bool { code == 561_017_449 }

    var fourCC: String? {
        guard let bits = UInt32(exactly: code) else { return nil }
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: bits >> UInt32($0)) }
        guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// How a conversation that Standby started came to its end, for `StandbyCenter.conversationEnded`.
struct StandbyConversationEnd: Equatable, Sendable {
    enum Why: String, CaseIterable, Sendable { case silence, goodbye, noSpeech = "no_speech", error, user, interrupted }
    var why: Why
    /// Messages that went out.
    var turns = 0
    var seconds = 0
    /// What kept it from starting.
    var fault: StandbyFault?
}

extension StandbyConversationEnd {
    /// The rows have no word for "not ready". It is an error, with the fault beside it.
    init(_ result: StandbyConversationResult) {
        self.init(why: Why(rawValue: result.why.rawValue) ?? .error, turns: result.turns, seconds: Int(result.seconds.rounded()),
                  fault: result.why == .notReady ? .chatNotReady : nil)
    }
}

/// The state of things every `beat_every_s` of audio. Counts and percentages are since the beat before.
struct StandbyBeat: Equatable, Sendable {
    enum Thermal: String, CaseIterable, Sendable { case nominal, fair, serious, critical }
    var up: Int
    var battery: Int?
    var charging: Bool?
    var thermal: Thermal
    var lowPower: Bool
    /// Share of the audio with the voice gate open, and share of the time spent scoring it (looks times the median look).
    var gatePercent: Int
    var looks: Int
    var lookMsP50: Int
    var lookMsP90: Int
    var stage2Percent: Int
    var buffers: Int
    var zeroBuffers: Int
    var out: StandbyPort?
    var otherAudio: Bool
    var memoryMB: Int?
    var wakes: Int
    var state: StandbyState
}

/// One answer from the ear test screen (phase B3).
struct StandbyEar: Equatable, Sendable {
    enum Answer: String, CaseIterable, Sendable { case same, click, different }
    enum Difference: String, CaseIterable, Sendable { case quieter, thinner, earpiece, btQuality = "bt_quality", paused }
    var recipe: StandbyRecipe
    var answer: Answer
    var differences: [Difference]
    var sham: Bool
    var part: Int
    var out: StandbyPort?
}

/// One line of the Standby log on his Mac (docs/voice/STANDBY.md, section 10). The cases take fixed lists and numbers
/// only, so a transcript, the phrase or a device name has no way in.
struct StandbyRow: Equatable, Sendable {
    enum Event: Equatable, Sendable {
        case arm(recipe: StandbyRecipe, out: StandbyPort?, input: StandbyPort?, rate: Int, why: StandbyArmReason)
        case disarm(StandbyDisarm)
        case pause(StandbyState.Pause)
        case resume(step: Int, ok: Bool, code: Int?)
        case wake(WakeEvent, sent: Bool)
        case conversation(StandbyConversationEnd)
        case stall(Int), restart(Int)
        case error(StandbyFault, at: StandbyFault.Site)
        case beat(StandbyBeat)
        case ear(StandbyEar)
    }

    /// Unix seconds.
    let time: Int
    let event: Event

    /// What the Mac takes for each number (STANDBY_EVENTS in Bridge/bridge_diagnostics.py). One value outside refuses the
    /// whole report with everything that is in it, so all of them are brought inside here.
    private enum Bound {
        static let count = 0...10_000_000_000, percent = 0...100, ms = 0...60_000, step = 0...5, part = 1...2
        static let rate = 0...384_000, talk = 0...86_400, armed = 0...366 * 86_400, megabytes = 0...65_536
    }

    var fields: [String: Any] {
        var out: [String: Any] = ["t": time]
        func put(_ name: String, _ value: Any?) { if let value { out[name] = value } }
        func put(_ name: String, _ value: Int?, in bound: ClosedRange<Int>) { put(name, value.map { min(bound.upperBound, max(bound.lowerBound, $0)) }) }
        switch event {
        case .arm(let recipe, let route, let input, let rate, let why):
            put("e", "arm"); put("recipe", recipe.id); put("out", route?.rawValue); put("in", input?.rawValue)
            put("rate", rate, in: Bound.rate); put("why", why.rawValue)
        case .disarm(let why): put("e", "disarm"); put("why", why.rawValue)
        case .pause(let why): put("e", "pause"); put("why", why.rawValue)
        case .resume(let step, let ok, let code): put("e", "resume"); put("step", step, in: Bound.step); put("ok", ok); put("code", code)
        case .wake(let wake, let sent):
            put("e", "wake"); put("look", wake.look, in: Bound.count); put("look_ms", wake.lookMs, in: Bound.ms)
            put("variant", wake.variant, in: Bound.count); put("sent", sent)
            // JSON has no word for a score that is not a number, and JSONSerialization raises on one.
            if wake.score.isFinite { put("score", (min(0, max(-100, Double(wake.score))) * 1_000).rounded() / 1_000) }
        case .conversation(let end):
            put("e", "conv"); put("why", end.why.rawValue); put("turns", end.turns, in: Bound.count); put("secs", end.seconds, in: Bound.talk)
        case .stall(let n): put("e", "stall"); put("n", n, in: Bound.count)
        case .restart(let n): put("e", "restart"); put("n", n, in: Bound.count)
        case .error(let fault, let site): put("e", "error"); put("code", fault.code); put("fourcc", fault.fourCC); put("at", site.rawValue)
        case .beat(let beat):
            put("e", "beat"); put("up", beat.up, in: Bound.armed); put("batt", beat.battery, in: Bound.percent); put("chg", beat.charging)
            put("therm", beat.thermal.rawValue); put("lpm", beat.lowPower); put("gate_pct", beat.gatePercent, in: Bound.percent)
            put("looks", beat.looks, in: Bound.count); put("look_ms_p50", beat.lookMsP50, in: Bound.ms); put("look_ms_p90", beat.lookMsP90, in: Bound.ms)
            put("stage2_pct", beat.stage2Percent, in: Bound.percent); put("bufs", beat.buffers, in: Bound.count)
            put("zero_bufs", beat.zeroBuffers, in: Bound.count); put("out", beat.out?.rawValue); put("other", beat.otherAudio)
            put("mem_mb", beat.memoryMB, in: Bound.megabytes); put("wakes", beat.wakes, in: Bound.count); put("state", beat.state.name)
        case .ear(let ear):
            put("e", "ear"); put("recipe", ear.recipe.id); put("ans", ear.answer.rawValue); put("diffs", ear.differences.map(\.rawValue))
            put("sham", ear.sham); put("part", ear.part, in: Bound.part); put("out", ear.out?.rawValue)
        }
        return out
    }
}

/// One post: rows of a single arming, oldest first, at most 24 and under 4,096 bytes.
struct StandbyBatch {
    struct Queued { let arm: UUID; let row: StandbyRow }
    static let maxRows = 24, sizeLimit = 4_096

    let body: [String: Any]
    let count: Int

    static func next(_ queue: [Queued], version: String, build: String) -> Self? {
        guard let arm = queue.first?.arm else { return nil }
        // The Mac takes digits and dots here, and nothing else but this one word.
        func release(_ text: String) -> String { text.range(of: "^[0-9.]{1,24}$", options: .regularExpression) == nil ? "unknown" : text }
        var rows = queue.prefix(maxRows).prefix { $0.arm == arm }.map(\.row.fields)
        while !rows.isEmpty {
            let body: [String: Any] = ["v": 1, "arm": arm.uuidString, "version": release(version), "build": release(build), "rows": rows]
            // The same call that encodes the request, so this is the size on the wire.
            if let data = try? JSONSerialization.data(withJSONObject: body), data.count < sizeLimit { return Self(body: body, count: rows.count) }
            rows.removeLast()
        }
        return nil
    }
}

/// Holds the rows until they are sent: at most 200, three tries for a batch, then it is dropped. All of it runs beside
/// the audio, never in its way.
@MainActor
final class StandbyReporter {
    typealias Post = ([String: Any]) async throws -> Void
    static let capacity = 200, tries = 3

    /// Sees every batch once, as it is encoded (the simulator probe's console line).
    var onBatch: (([String: Any]) -> Void)?

    private let version: String, build: String
    private let post: () -> Post?
    private let wait: (Int) async -> Void
    private var queue: [StandbyBatch.Queued] = []
    private var sending: Task<Void, Never>?

    /// `post` gives the way to the Mac that is signed in now, or nil when sharing is off or there is none. Nothing is
    /// kept then. `wait` is the pause after a failed try.
    init(version: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
         build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
         post: @escaping () -> Post?, wait: @escaping (Int) async -> Void = { try? await Task.sleep(for: .seconds($0 * 4)) }) {
        (self.version, self.build, self.post, self.wait) = (version, build, post, wait)
    }

    func add(_ row: StandbyRow, arm: UUID) {
        guard post() != nil else { return forget() }
        queue.append(StandbyBatch.Queued(arm: arm, row: row))
        if queue.count > Self.capacity { queue.removeFirst(queue.count - Self.capacity) }
    }

    /// Sends what is waiting, rows added in the same turn together. Called again while a send runs, it does nothing:
    /// the running one takes new rows too.
    func flush() {
        guard post() != nil else { return forget() }
        guard sending == nil else { return }
        sending = Task { [weak self] in
            while let self, await self.sendOne() {}
            self?.sending = nil
        }
    }

    /// Before the app signs out or switches Macs, while `post` still leads to the old one: what waits goes there, in
    /// one try, and nothing of it to the next Mac.
    func close() {
        if let send = post(), let batch = StandbyBatch.next(queue, version: version, build: build) {
            onBatch?(batch.body)
            Task { try? await send(batch.body) }
        }
        forget()
    }

    private func forget() { queue.removeAll() }

    private func sendOne() async -> Bool {
        guard let send = post() else { forget(); return false }
        guard let batch = StandbyBatch.next(queue, version: version, build: build) else { return false }
        queue.removeFirst(batch.count)
        onBatch?(batch.body)
        for attempt in 1...Self.tries {
            do { try await send(batch.body); return true }
            catch { if attempt < Self.tries { await wait(attempt) } }
        }
        return true
    }
}
