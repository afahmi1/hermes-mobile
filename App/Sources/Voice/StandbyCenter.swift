import Foundation
import Observation

/// What happened to the microphone underneath Standby.
enum StandbyAudioEvent: Equatable, Sendable {
    /// Each notification as it comes. On iOS 27 there are two for one event.
    case interruption(StandbyNotice)
    case callBegan, callEnded, routeChanged, mediaReset
    /// The input runs and delivers nothing, or only exact zeros (P8).
    case stalled
    /// iOS stopped the engine, as it does when the hardware format changes.
    case engineStopped
}

/// The input and its route right now, for the diagnostics. Buffers count from the start of the arming.
struct StandbyReadings: Equatable, Sendable {
    var buffers = 0, zeroBuffers = 0
    var out: StandbyPort?, input: StandbyPort?
    var rate = 0
    var otherAudio = false
}

/// The phone's own condition, for the heartbeat.
struct StandbyVitals: Equatable, Sendable {
    var battery: Int?, charging: Bool?
    var thermal = StandbyBeat.Thermal.nominal
    var lowPower = false
    var memoryMB: Int?
}

/// The microphone side of Standby. `StandbyEngine` is the device's; tests use a fake. Calls take effect in the order
/// they are made, and none of them blocks the main thread.
@MainActor
protocol StandbyAudio: AnyObject {
    var onEvent: ((StandbyAudioEvent) -> Void)? { get set }
    /// Every system call that failed, those it recovered from included.
    var onFault: ((StandbyFault, StandbyFault.Site) -> Void)? { get set }
    var readings: StandbyReadings { get }
    /// Starts reporting, with a call that is already on. Before the first arming, so that Standby never arms into a call.
    func watch()
    /// Foreground only (P1, P2). Takes the base hold, sets up the session and starts the input, which hands `samples`
    /// 16 kHz mono off the main thread, in order. Nil once the microphone delivers. On a fault it has let go of everything.
    func arm(_ recipe: StandbyRecipe, samples: @escaping @Sendable ([Float]) -> Void) async -> StandbyFault?
    /// P4: one try to get the microphone back, with the plan's calls in the plan's order. `more`: another one follows if the
    /// engine does not start. It tells no `onFault`: what went wrong is in the answer.
    func resume(_ plan: StandbyResumePlan, more: Bool) async -> StandbyTry
    /// P8: a new engine on the live session.
    func restart() async -> StandbyFault?
    /// Tells `callEnded` if the call that was told is over by now.
    func checkCall()
    func checkRoute()
    /// Stops the input and leaves the session alone (P3).
    func halt()
    /// Gives the session and the base hold back.
    func disarm()
}

/// The time iOS gives an app that has lost its audio (P4). It is held from the moment an interruption begins until the
/// microphone is back or given up, so that a short interruption is not lost to suspension. iOS ends an app that keeps such a
/// task past its time, so its expiration handler gives it back too, and each one is given back once.
@MainActor
final class StandbyAllowance {
    /// Nil when iOS gives none.
    private let begin: (_ expired: @escaping @MainActor () -> Void) -> Int?
    private let end: (Int) -> Void
    private var task: Int?

    init(begin: @escaping (_ expired: @escaping @MainActor () -> Void) -> Int?, end: @escaping (Int) -> Void) { (self.begin, self.end) = (begin, end) }

    /// Asking again while it is held changes nothing. After it ran out, asking again gets a new one.
    func keep(_ on: Bool) {
        if !on { return giveBack() }
        if task == nil { task = begin { self.giveBack() } }  // not weak: the task has to be given back whoever is left
    }

    private func giveBack() {
        guard let task else { return }
        self.task = nil
        end(task)
    }
}

/// iOS's side of the card in the Dynamic Island (`StandbyIsland`). Any of these may take its time, so none runs on the main thread.
protocol StandbyCards: Sendable {
    func clear() async
    /// False when iOS did not take it. `gone` is told if it goes later and the app did not end it.
    func show(_ card: StandbyIsland.Card, gone: @escaping @MainActor @Sendable (StandbyIsland.End) -> Void) async -> Bool
    func change(_ card: StandbyIsland.Card) async
    func close(_ card: StandbyIsland.Card) async
    /// How it went, nil while it is there.
    func check() async -> StandbyIsland.End?
}

/// Carries out what the island decides, one thing after the other and beside everything else: Standby never waits for a card.
@MainActor
final class StandbyIslandRunner {
    private let cards: any StandbyCards
    /// "Listening" must not stay there because iOS suspended the app before it could say "paused".
    private let allowance: StandbyAllowance
    private let now: () -> Date
    private var island: StandbyIsland
    private var last: Task<Void, Never>?
    private var waiting = 0

    init(_ cards: any StandbyCards, allowance: StandbyAllowance, island: StandbyIsland = StandbyIsland(), now: @escaping () -> Date = { Date() }) {
        (self.cards, self.allowance, self.island, self.now) = (cards, allowance, island, now)
    }

    func take(_ event: StandbyIsland.Event) {
        let effects = island.take(event, at: now())
        guard !effects.isEmpty else { return }
        waiting += 1
        allowance.keep(true)
        last = Task { [last] in
            await last?.value
            for effect in effects { await perform(effect) }
            waiting -= 1
            if waiting == 0 { allowance.keep(false) }
        }
    }

    private func perform(_ effect: StandbyIsland.Effect) async {
        switch effect {
        case .clear: await cards.clear()
        case .show(let number, let card):
            if await !cards.show(card, gone: { [weak self] in self?.take(.gone(number, $0)) }) { take(.refused(number)) }
        case .change(let card): await cards.change(card)
        case .close(let card): await cards.close(card)
        case .check(let number): if let end = await cards.check() { take(.gone(number, end)) }
        }
    }
}

/// The last 8 s the microphone heard, in memory only, numbered from the first sample of this arming, and everyone who
/// listens on from there. The numbers count what was heard: across an interruption they go on without a jump.
final class StandbyRing: @unchecked Sendable {
    static let rate = 16_000
    /// A reader this many tap buffers behind, a minute, has stopped reading.
    private static let backlog = 600

    private struct Reader {
        var next: Int64
        let out: AsyncStream<[Float]>.Continuation
    }

    private let lock = NSLock()
    private var store: [Float]
    private var end: Int64 = 0
    private var readers: [UUID: Reader] = [:]
    private var arrival: AsyncStream<Void>.Continuation?
    private var beatEvery: Int64, nextBeat: Int64
    private var closed = false

    init(seconds: Int = 8, beatEvery: Double = 600) {
        store = [Float](repeating: 0, count: seconds * Self.rate)
        self.beatEvery = Int64(beatEvery * Double(Self.rate))
        nextBeat = self.beatEvery
    }

    /// The number the next sample gets.
    var head: Int64 { lock.withLock { end } }

    /// Counts the seconds between heartbeats from now on.
    func beat(every seconds: Double) {
        lock.withLock { beatEvery = Int64(seconds * Double(Self.rate)); nextBeat = end + beatEvery }
    }

    /// True when this piece makes a heartbeat due. The audio is the clock, so it also ticks with the phone locked.
    func append(_ samples: [Float]) -> Bool {
        var stuck: [AsyncStream<[Float]>.Continuation] = []
        // Outside the lock: finishing calls back into `leave`.
        defer { stuck.forEach { $0.finish() } }
        return lock.withLock {
            guard !closed, !samples.isEmpty else { return false }
            let start = end
            for (offset, sample) in samples.enumerated() { store[Int((start + Int64(offset)) % Int64(store.count))] = sample }
            end += Int64(samples.count)
            for (id, reader) in readers where reader.next < end {
                if case .dropped = reader.out.yield(Array(samples[Int(max(0, reader.next - start))...])) {
                    stuck.append(reader.out)
                    readers[id] = nil
                } else {
                    readers[id]?.next = end
                }
            }
            arrival?.yield()
            guard end >= nextBeat else { return false }
            nextBeat = end + beatEvery
            return true
        }
    }

    /// At most `limit` samples from `index` on, with the number of the first: later than asked once `index` has left
    /// the ring.
    func read(from index: Int64, limit: Int = .max) -> (start: Int64, samples: [Float]) {
        lock.withLock { let start = first(from: index); return (start, copy(start..<min(end, start + Int64(min(limit, store.count))))) }
    }

    /// What is still in the ring from `index` on, then the live audio: no gap, no repeat, because joining and appending
    /// share one lock. Ends when Standby stops, and for a reader that fell a minute behind: it is never handed a hole,
    /// and never holds more than that minute in memory.
    func stream(from index: Int64) -> AsyncStream<[Float]> {
        AsyncStream(bufferingPolicy: .bufferingOldest(Self.backlog)) { out in
            let id = UUID()
            out.onTermination = { [weak self] _ in self?.leave(id) }
            let joined = lock.withLock { () -> Bool in
                guard !closed else { return false }
                let start = first(from: index)
                if start < end { out.yield(copy(start..<end)) }
                readers[id] = Reader(next: max(start, end), out: out)
                return true
            }
            if !joined { out.finish() }
        }
    }

    /// One tick whenever something was appended, however much. For the one listener.
    func arrivals() -> AsyncStream<Void> {
        let (ticks, out) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let old = lock.withLock { () -> AsyncStream<Void>.Continuation? in
            defer { arrival = closed ? nil : out }
            return arrival
        }
        old?.finish()
        if lock.withLock({ closed }) { out.finish() }
        return ticks
    }

    /// Forgets the audio and ends every stream.
    func close() {
        let (outs, tick) = lock.withLock { () -> ([Reader], AsyncStream<Void>.Continuation?) in
            defer { closed = true; store = [0]; readers = [:]; arrival = nil }
            return (Array(readers.values), arrival)
        }
        // Outside the lock: finishing calls back into `leave`.
        for reader in outs { reader.out.finish() }
        tick?.finish()
    }

    private func leave(_ id: UUID) { lock.withLock { readers[id] = nil } }

    /// Call with the lock held.
    private func first(from index: Int64) -> Int64 { max(index, end - min(end, Int64(store.count))) }

    private func copy(_ range: Range<Int64>) -> [Float] { range.map { store[Int($0 % Int64(store.count))] } }
}

/// Feeds the detector from the ring: one task, in order, never on the audio thread. The detector numbers its audio from
/// its last reset; this turns its positions back into the ring's.
@MainActor
final class StandbyListener {
    /// Half a second at most, so a pause takes hold soon.
    nonisolated private static let piece = StandbyRing.rate / 2

    private let detector: any WakeDetecting
    private let ring: StandbyRing
    private let onWake: (WakeEvent) -> Void
    private var wanted = false
    private var run = 0
    private var loop: Task<Void, Never>?
    private var preparing: Task<Void, Error>?
    /// What the detector counted before its last reset.
    private var before = WakeStats()

    init(_ detector: any WakeDetecting, ring: StandbyRing, onWake: @escaping (WakeEvent) -> Void) {
        (self.detector, self.ring, self.onWake) = (detector, ring, onWake)
    }

    /// Loads or changes what it listens for, in the middle of listening too. One at a time and never beside a feed, so
    /// the last call decides.
    func prepare(_ phrases: WakePhraseSet, tuning: WakeTuning) async throws {
        // Taken now: a loop started later waits for this task, and must not be waited for by it.
        let earlier = preparing, running = loop
        running?.cancel()
        let mine = Task { [detector, weak self] in
            _ = await earlier?.result
            await running?.value
            self?.bank(await detector.stats())
            try await detector.prepare(phrases, tuning: tuning)
        }
        preparing = mine
        try await mine.value
        if wanted, preparing == mine { start() }
    }

    /// Listens from now on. What was said before, the phrase that woke it included, is not heard again.
    func start() {
        wanted = true
        run += 1
        // "Now" is this call, not the moment the task gets its turn: nothing said in between is lost.
        let last = loop, mine = run, loading = preparing, from = ring.head
        last?.cancel()
        loop = Task.detached(priority: .utility) { [detector, ring, weak self] in
            await last?.value  // so two feeds never overlap
            _ = await loading?.result
            guard !Task.isCancelled else { return }
            var base = from, next = from
            await Self.reset(detector, self)
            for await _ in ring.arrivals() {
                while !Task.isCancelled {
                    let (start, samples) = ring.read(from: next, limit: Self.piece)
                    if samples.isEmpty { break }
                    if start != next {  // more than the ring behind: begin again after the hole
                        await Self.reset(detector, self)
                        base = start
                    }
                    next = start + Int64(samples.count)
                    guard var wake = await detector.feed(samples) else { continue }
                    guard !Task.isCancelled else { return }
                    wake.phraseEnd += base
                    await self?.heard(wake, in: mine)
                    return  // quiet until it is started again
                }
                if Task.isCancelled { return }
            }
        }
    }

    func stop() {
        wanted = false
        loop?.cancel()
    }

    /// Everything counted since the arming.
    func stats() async -> WakeStats { Self.sum(before, await detector.stats()) }

    /// Up to the last time the detector was made ready or began to listen.
    var earlierFailures: Int { before.failures }

    private func heard(_ wake: WakeEvent, in run: Int) {
        guard wanted, run == self.run else { return }
        wanted = false
        onWake(wake)
    }

    private func bank(_ stats: WakeStats) { before = Self.sum(before, stats) }

    nonisolated private static func reset(_ detector: any WakeDetecting, _ owner: StandbyListener?) async {
        let counted = await detector.stats()
        await detector.reset()
        await owner?.bank(counted)
    }

    nonisolated private static func sum(_ a: WakeStats, _ b: WakeStats) -> WakeStats {
        WakeStats(fedSeconds: a.fedSeconds + b.fedSeconds, gateOpenSeconds: a.gateOpenSeconds + b.gateOpenSeconds, looks: a.looks + b.looks,
                  lookMsP50: b.looks > 0 ? b.lookMsP50 : a.lookMsP50, lookMsP90: b.looks > 0 ? b.lookMsP90 : a.lookMsP90, wakes: a.wakes + b.wakes,
                  failures: a.failures + b.failures)
    }
}

/// What has to be settled on this phone before Standby arms (docs/voice/STANDBY.md, section 6), in the order he would
/// settle it. What the bridge has to offer comes after.
struct StandbyChecks {
    var signedIn: () -> Bool = { true }
    var phraseUsable: () -> Bool = { true }
    var microphoneAllowed: () -> Bool = { true }
    var voiceModelsInstalled: () -> Bool = { true }
    var wakeModelsInstalled: () -> Bool = { true }
    /// He allowed every AI provider that would get his words. Nil while the Mac has not said which they are.
    var consentGiven: () async -> Bool? = { true }

    /// The first thing missing, nil when all is settled.
    func missing() async -> StandbyNeed? {
        if !signedIn() { return .signIn }
        if !phraseUsable() { return .phrase }
        if !microphoneAllowed() { return .microphone }
        if !voiceModelsInstalled() { return .voiceModels }
        if !wakeModelsInstalled() { return .wakeModels }
        guard let consent = await consentGiven() else { return .unreachable }
        return consent ? nil : .aiConsent
    }
}

/// Everything the center uses, injected so the tests can swap any of it. `StandbyCenter.app` is the real set.
struct StandbyDependencies {
    var audio: any StandbyAudio
    var settings = StandbySettings()
    var clock: any VoiceClock
    var reporter: StandbyReporter
    var makeDetector: () -> any WakeDetecting
    var checks = StandbyChecks()
    /// Nil when the Mac did not answer.
    var capabilities: () async -> BridgeCapabilities?
    /// The JSON of `GET /m/standby/config`.
    var tuning: () async throws -> Data
    /// Starts the conversation for a wake. Report its end with `conversationEnded`.
    var converse: (WakeEvent) async -> Void
    /// Ends voice mode if it is borrowing the session: borrowers stop before Standby lets go (section 4).
    var stopBorrowers: () -> Void = {}
    var notice: (Bool) -> Void = { _ in }
    var alarm: (StandbyAlarm) -> Void = { _ in }
    var stayAwake: (Bool) -> Void = { _ in }
    /// For the Dynamic Island. It must return at once.
    var island: (StandbyIsland.Event) -> Void = { _ in }
    var vitals: () -> StandbyVitals = { StandbyVitals() }
    var situation: () -> StandbySituation = { StandbySituation() }
    /// Seconds of audio between heartbeats in place of the Mac's, for a test.
    var beatEvery: Double?
    var now: () -> Date = { Date() }
}

/// Standby for the whole app (docs/voice/STANDBY.md): holds the state, does what the state machine asks for, and hands
/// the microphone's audio to a conversation. Owned by `AppModel`; needs no screen.
@MainActor @Observable
final class StandbyCenter {
    enum Phase { case active, inactive, background }

    private struct Arming: Equatable {
        let id = UUID()
        let began: Date
        /// Its `arm` row went out, so its end is reported too.
        var told = false
        var stalls = 0, restarts = 0, interruptions = 0
    }
    /// One interruption, from the moment the microphone was taken until it is back. `noticed`: iOS has said that it began.
    private struct Taken { let number: Int, began: Int; var noticed = false }
    /// What iOS said last, while its twin can still come. `at` is the clock's, for that.
    private struct Said { let notice: StandbyNotice, moment: StandbyMoment, time: Int, at: Int }
    private struct Talk { let id = UUID(), wake: WakeEvent, arm: UUID, time: Int, gateway: UUID }
    /// The conversation that the task running now was started for.
    @TaskLocal private static var own: Talk?

    private(set) var state = StandbyState.off
    /// What keeps Standby from arming. Nil when nothing does, or when it has not looked yet.
    private(set) var need: StandbyNeed?
    /// Every change of state, in order.
    @ObservationIgnored var onTransition: ((StandbyState) -> Void)?

    @ObservationIgnored private let deps: StandbyDependencies
    @ObservationIgnored private var machine = StandbyMachine()
    @ObservationIgnored private var inbox: [StandbyEvent] = []
    @ObservationIgnored private var tuning: StandbyTuning
    /// What the signed-in Mac's bridge listed last. `gateway` changes with the Mac, so a late answer is not kept.
    @ObservationIgnored private var listed: BridgeCapabilities? { didSet { deps.reporter.detailed = detailed } }
    @ObservationIgnored private var listedJustNow = false
    @ObservationIgnored private var gateway = UUID()
    @ObservationIgnored private var arming: Arming?
    @ObservationIgnored private var lastArm: UUID?
    @ObservationIgnored private var ring: StandbyRing?
    @ObservationIgnored private var listener: StandbyListener?
    @ObservationIgnored private var talk: Talk?
    @ObservationIgnored private var climbBegan = 0
    @ObservationIgnored private var taken: Taken?
    @ObservationIgnored private var said: Said?
    @ObservationIgnored private var saidTimer: (any VoiceTimer)?
    @ObservationIgnored private var timer: (any VoiceTimer)?
    @ObservationIgnored private var beaten: (at: Date, stats: WakeStats, readings: StandbyReadings)?
    /// The arming whose detector was asked for its counts and has not answered.
    @ObservationIgnored private var asking: UUID?
    /// The failed looks that are dealt with: up to the last heartbeat, or up to the detector's last new start.
    @ObservationIgnored private var failuresSeen = 0

    init(_ deps: StandbyDependencies) {
        self.deps = deps
        tuning = StandbyTuning(answer: deps.settings.tuningData)
        machine = StandbyMachine(alarmed: deps.settings.enabled, beatEvery: deps.beatEvery ?? tuning.beatEvery)
        deps.audio.onEvent = { [weak self] in self?.heard($0) }
        deps.audio.onFault = { [weak self] fault, site in self?.report(.error(fault, at: site)) }
    }

    // MARK: what the app and the screens call

    var enabled: Bool { deps.settings.enabled }

    /// Why Standby is not listening though it should be, in one plain line.
    var reason: String? {
        if let need { return need.text }
        switch state {
        case .failed(.audio): return "The microphone could not start. Open Prometheus again to retry."
        case .failed(.detector): return "The wake phrase models are not working. Open Prometheus again to retry."
        case .paused(.interrupted): return "Paused: another app has the microphone."
        case .paused(.call): return "Paused during your call."
        case .paused(.needsForeground): return "Paused. Open Prometheus to turn it back on."
        case .paused(.borrowerBusy): return "Paused while voice mode or a recording runs."
        case .off, .arming, .listening, .conversation: return nil
        }
    }

    func setEnabled(_ on: Bool) {
        deps.settings.enabled = on
        if on { deps.audio.watch() }
        send(on ? .turnedOn : .turnedOff)
    }

    func appPhase(_ phase: Phase) {
        if enabled { deps.audio.watch() }
        if machine.enabled != enabled { send(enabled ? .turnedOn : .turnedOff) }
        send(phase == .active ? .appActive : .appNotActive)
        deps.island(phase == .active ? .opened : .closed)
    }

    /// Something Standby waits for may have changed: signed in, the Mac answers again, a permission, a download.
    func recheck() { send(.recheck) }

    /// Before the app signs out or switches to another Mac.
    func gatewayWillChange(signingOut: Bool) {
        send(signingOut ? .signedOut : .gatewayChanged)
        deps.reporter.close()
        (gateway, listed, listedJustNow) = (UUID(), nil, false)
        deps.settings.tuningData = nil
        tuning = .standard
    }

    /// Voice mode or the memo recorder started or ended.
    func borrowersChanged(_ busy: Bool) { send(busy ? .borrowerBegan : .borrowerEnded) }

    /// He changed the phrase or enrolled a new spelling: listen for it from now on, or arm if that was what was missing.
    func phraseChanged() {
        if let listener { prepare(listener, machine.arming) } else { recheck() }
    }

    /// 16 kHz mono from the sample numbered `index` on (`WakeEvent.phraseEnd` counts the same way): what the last 8 s
    /// still hold, then live, without a gap or a repeat. Ends when Standby stops or loses the microphone for good.
    func audio(from index: Int64) -> AsyncStream<[Float]> { ring?.stream(from: index) ?? AsyncStream { $0.finish() } }

    /// The Mac may ask for more. But the conversation takes the phrase out of the first 512 ms it hears (`VoiceWakeTail`), so
    /// with a longer lead a part of the phrase could end up in his message (section 8).
    private static let longestLeadMs = 300

    /// What a conversation's recognizer should hear: from a little before the end of the phrase (`lead_ms`).
    func audio(after wake: WakeEvent) -> AsyncStream<[Float]> {
        audio(from: wake.phraseEnd - Int64(min(Self.longestLeadMs, tuning.wake.leadMs) * StandbyRing.rate / 1_000))
    }

    #if DEBUG
    /// The clock of the simulator probe.
    var heardSamples: Int64 { ring?.head ?? 0 }
    #endif

    /// The conversation a wake started is over. Standby listens again. One that still waited for the Mac ends when the next
    /// one takes its place: such a late end is written down and ends nothing.
    func conversationEnded(_ end: StandbyConversationEnd) {
        guard let talk = Self.own ?? talk else { return }
        let late = talk.id != self.talk?.id
        if !late { self.talk = nil }
        if talk.gateway == gateway {  // else it is no business of the Mac he uses now
            report(.wake(talk.wake, sent: end.turns > 0), arm: talk.arm, at: talk.time)
            report(.conversation(end), arm: talk.arm)
            if let fault = end.fault { report(.error(fault, at: .conversation), arm: talk.arm) }
        }
        if late { return }
        send(.conversationEnded)
        // Every wake from now on could end like this one, with nobody the wiser.
        if end.fault != nil { Task { [id = machine.arming] in _ = await withdrawn(id) } }
    }
}

// MARK: the state machine and what it asks for

extension StandbyCenter {
    private var seconds: Int { Int(deps.now().timeIntervalSince1970) }

    /// The signed-in Mac takes rows of version 2.
    private var detailed: Bool { listed?.standbyDiagnostics == true && listed?.standbyDiagnosticsV2 == true }

    /// Only to a bridge that takes these rows.
    private func report(_ event: StandbyRow.Event, arm: UUID? = nil, at time: Int? = nil) {
        let row = StandbyRow(time: time ?? seconds, event: event)
        guard let arm = arm ?? arming?.id ?? (row.isVersion2 ? nil : lastArm), listed?.standbyDiagnostics == true, detailed || !row.isVersion2 else { return }
        deps.reporter.add(row, arm: arm)
        deps.reporter.flush()
    }

    /// One event at a time. One that arrives while another's effects are carried out waits for its turn.
    private func send(_ event: StandbyEvent) {
        inbox.append(event)
        guard inbox.count == 1 else { return }
        while let next = inbox.first { step(next); inbox.removeFirst() }
    }

    private func step(_ event: StandbyEvent) {
        let (next, effects) = StandbyMachine.reduce(machine, event)
        let changed = next.state != machine.state
        machine = next
        if need != next.need { need = next.need }
        if case .stalled = event, !effects.isEmpty, let count = arming?.stalls {
            arming?.stalls = count + 1
            report(.stall(count + 1))
        }
        if changed {
            state = next.state
            if case .paused(let why) = state {
                if taken == nil, why == .interrupted || why == .call { beginInterruption() }
                report(.pause(why, number: why == .borrowerBusy ? nil : taken?.number))
            }
            // The microphone is back, or Standby is over.
            if ![.paused(.interrupted), .paused(.call), .paused(.needsForeground)].contains(state) { taken = nil }
            onTransition?(state)
        }
        effects.forEach(perform)
        // After the microphone's calls, and out of date when the alarm would ring.
        let holds = effects.compactMap { if case .alarm(.set(let after)) = $0 { return after } else { return nil } }.last
        if changed || holds != nil { deps.island(.standby(state, holds: holds)) }
        if changed, state == .listening { pulse() }
    }

    private func heard(_ event: StandbyAudioEvent) {
        let now = Double(deps.clock.nowMs) / 1_000
        switch event {
        case .interruption(let notice): heard(notice)
        case .callBegan: send(.callBegan)
        case .callEnded: send(.callEnded)
        case .routeChanged: send(.routeChanged)
        case .mediaReset: send(.mediaReset)
        case .stalled: send(.stalled(at: now))
        case .engineStopped: send(.engineStopped(at: now))
        }
    }

    private func perform(_ effect: StandbyEffect) {
        switch effect {
        case .check(let id): Task { await check(id) }
        case .arm(let id, let why): arm(id, why)
        case .refresh(let id): Task { await refresh(id) }
        case .feed(let on): if on { listener?.start() } else { listener?.stop() }
        case .prepare(let id): if let listener { prepare(listener, id) }
        case .halt: deps.audio.halt()
        case .resume(let id, let step): resume(id, step)
        case .resumeLater(let id, let step, let at):
            later(Int(at * 1_000) - (deps.clock.nowMs - climbBegan), .resumeDue(id, step: step))
        case .retry(let id): retry(id)
        case .retryLater(let id, let wait): later(Int(wait * 1_000), .retryDue(id))
        case .checkCall: deps.audio.checkCall()
        case .restart(let id): restart(id)
        case .restartLater(let id, let wait): later(Int(wait * 1_000), .restartDue(id))
        case .checkRoute: deps.audio.checkRoute()
        case .converse(let wake):
            let talk = Talk(wake: wake, arm: arming?.id ?? UUID(), time: seconds, gateway: gateway)
            self.talk = talk
            Task { await Self.$own.withValue(talk) { await deps.converse(wake) } }
        case .notice(let on): deps.notice(on)
        case .alarm(let alarm): deps.alarm(alarm)
        case .stayAwake(let on): deps.stayAwake(on)
        case .letGo: letGo()
        case .disarm(let why):
            deps.stopBorrowers()
            letGo()
            deps.audio.disarm()
            deps.stayAwake(false)
            if arming?.told == true { report(.disarm(why)) }
            (arming, beaten) = (nil, nil)
        }
    }

    /// One timer is enough: a restart waits only while the microphone is live, a resume only while it is lost, and a quiet
    /// try only while no resume does.
    private func later(_ ms: Int, _ event: StandbyEvent) {
        timer?.cancel()
        timer = deps.clock.schedule(afterMs: max(0, ms)) { [weak self] in self?.send(event) }
    }

    // MARK: arming

    /// While armed: what is his to settle ends Standby. A Mac that is away does not, for the microphone could not come back.
    private func withdrawn(_ id: Int) async -> Bool {
        guard let missing = await deps.checks.missing(), missing != .unreachable else { return false }
        send(.notReady(id, missing))
        return true
    }

    private func check(_ id: Int) async {
        let mac = gateway
        if let missing = await deps.checks.missing() { return send(.notReady(id, missing)) }
        // Once the bridge has said yes it is not asked before arming: the time he has the app open can be short.
        // `refresh` asks right after.
        if listed?.standby != true {
            let answer = await deps.capabilities()
            guard mac == gateway else { return }
            guard let answer else { return send(.notReady(id, .unreachable)) }
            (listed, listedJustNow) = (answer, true)
        }
        send(listed?.standby == true ? .ready(id) : .notReady(id, .bridge))
    }

    private func arm(_ id: Int, _ why: StandbyArmReason) {
        letGo()
        let recipe = deps.settings.recipe(from: tuning), ring = StandbyRing(beatEvery: deps.beatEvery ?? tuning.beatEvery)
        let listener = StandbyListener(deps.makeDetector(), ring: ring) { [weak self] in self?.send(.wake($0)) }
        let arming = Arming(began: deps.now())
        (self.ring, self.listener, self.arming, lastArm, beaten, failuresSeen, taken) = (ring, listener, arming, arming.id, nil, 0, nil)
        let heard: @Sendable ([Float]) -> Void = { [weak self] samples in
            if ring.append(samples) { Task { @MainActor in self?.beat() } }
        }
        Task {
            let fault = await deps.audio.arm(recipe, samples: heard)
            guard self.ring === ring else { return }  // he turned it off while it started
            if let fault { return send(.armFailed(id, notActive: fault == .notActive)) }
            let now = deps.audio.readings
            self.arming?.told = true
            report(.arm(recipe: recipe, out: now.out, input: now.input, rate: now.rate, why: why))
            send(.armed(id))
            pulse()
            prepare(listener, id)
            await refresh(id)
        }
    }

    private func prepare(_ listener: StandbyListener, _ id: Int) {
        Task {
            do {
                try await listener.prepare(deps.settings.phrases, tuning: tuning.wake)
                if self.listener === listener { failuresSeen = max(failuresSeen, listener.earlierFailures) }
                send(.detectorReady(id))
            } catch {
                guard self.listener === listener else { return }
                report(.error(StandbyFault(error), at: .detector))
                send(.detectorFailed(id))
            }
        }
    }

    /// While armed: is Standby still allowed, and has his Mac new tuning? A Mac that does not answer changes nothing.
    private func refresh(_ id: Int) async {
        let mac = gateway
        if !listedJustNow, let answer = await deps.capabilities(), mac == gateway { listed = answer }
        listedJustNow = false
        guard mac == gateway else { return }
        if listed?.standby == false { return send(.notReady(id, .bridge)) }
        if await withdrawn(id) { return }
        guard mac == gateway, listed?.standbyTuning == true, let answer = try? await deps.tuning(), mac == gateway else { return }
        let old = tuning
        deps.settings.tuningData = answer
        tuning = StandbyTuning(answer: answer)
        if deps.beatEvery == nil, tuning.beatEvery != old.beatEvery {
            ring?.beat(every: tuning.beatEvery)
            pulse()
        }
        if tuning.wake != old.wake, let listener { prepare(listener, machine.arming) }
    }

    /// Ends the audio streams, forgets what was heard and drops the detector with its models.
    private func letGo() {
        timer?.cancel()
        listener?.stop()
        ring?.close()
        (timer, listener, ring) = (nil, nil, nil)
    }

    // MARK: getting the microphone back

    private func resume(_ id: Int, _ step: Int) {
        if step == 0 { climbBegan = deps.clock.nowMs }
        attempt(step, isNews: { _ in true }) { .resumed(id, step: step, $0) }
    }

    /// While iOS has not said that the interruption is over it refuses most tries, and that is no news.
    private func retry(_ id: Int) {
        climbBegan = deps.clock.nowMs  // it can turn out to be a climb's first try
        attempt(0, isNews: { if case .notStarted = $0 { return true } else { return $0 == .ok } }) { .retried(id, $0) }
    }

    private func attempt(_ step: Int, isNews: @escaping (StandbyEvent.Resume) -> Bool, then event: @escaping (StandbyEvent.Resume) -> StandbyEvent) {
        let arm = arming?.id, plan = tuning.resume, more = machine.startsAgain(after: step, of: plan.starts), at = moment()
        Task {
            let done = await deps.audio.resume(plan, more: more)
            guard arm == arming?.id else { return }
            let end = done.end(of: plan.starts)
            if isNews(end) {
                for call in done.calls { report(.tried(call, step: step, plan, at)) }
                for fault in done.calls.compactMap(\.fault) + [done.hopeless].compactMap({ $0 }) { report(.error(fault, at: .resume)) }
                report(.resume(step: step, ok: done.fault == nil, code: done.fault?.code, number: at.number))
            }
            send(event(end))
        }
    }

    // MARK: what iOS says about an interruption

    /// iOS 27 tells of one event in its old way and in its new one, moments apart. The first of the two counts, and the
    /// second is only written down with it.
    private static let twinWithinMs = 1_000

    private func heard(_ notice: StandbyNotice) {
        if let said, said.notice.kind.twin == notice.kind, !said.notice.isOwn, deps.clock.nowMs - said.at <= Self.twinWithinMs { return tellWhatWasSaid(notice) }
        tellWhatWasSaid()
        if notice.isOwn { return report(.said(notice, twin: nil, moment())) }
        // Taken again before it was back: that is another interruption, with its own number and its own beginning.
        if notice.kind.takes, machine.state.isArmed, taken?.noticed != false { beginInterruption() }
        if notice.kind.takes { taken?.noticed = true }
        said = Said(notice: notice, moment: moment(), time: seconds, at: deps.clock.nowMs)
        saidTimer = deps.clock.schedule(afterMs: Self.twinWithinMs) { [weak self] in self?.tellWhatWasSaid() }
        send(notice.kind.takes ? .interruptionBegan : .interruptionEnded)
    }

    private func tellWhatWasSaid(_ twin: StandbyNotice? = nil) {
        saidTimer?.cancel()
        if let said { report(.said(said.notice, twin: twin, said.moment), at: said.time) }
        (said, saidTimer) = (nil, nil)
    }

    private func beginInterruption() {
        guard let count = arming?.interruptions else { return }
        arming?.interruptions = count + 1
        taken = Taken(number: count + 1, began: seconds)
    }

    /// Asked for only when somebody takes the answer: it is a call to iOS.
    private func moment() -> StandbyMoment {
        detailed ? StandbyMoment(number: taken?.number, since: taken.map { seconds - $0.began }, situation: deps.situation()) : StandbyMoment()
    }

    private func restart(_ id: Int) {
        let count = (arming?.restarts ?? 0) + 1
        arming?.restarts = count
        report(.restart(count))
        Task { send(.restarted(id, ok: await deps.audio.restart() == nil)) }
    }

    // MARK: the heartbeat

    private func beat() {
        guard let listener, let arming else { return }
        guard asking != arming.id else { return pulse(failures: 1, .noAnswer) }
        asking = arming.id
        Task {
            let stats = await listener.stats()
            guard self.arming?.id == arming.id else { return }
            asking = nil
            let now = deps.now(), readings = deps.audio.readings, vitals = deps.vitals()
            let last = beaten ?? (arming.began, WakeStats(), StandbyReadings())
            let looks = max(0, stats.looks - last.stats.looks), fed = stats.fedSeconds - last.stats.fedSeconds
            let open = stats.gateOpenSeconds - last.stats.gateOpenSeconds, passed = max(1, now.timeIntervalSince(last.at))
            beaten = (now, stats, readings)
            report(.beat(StandbyBeat(
                up: Int(now.timeIntervalSince(arming.began)), battery: vitals.battery, charging: vitals.charging, thermal: vitals.thermal,
                lowPower: vitals.lowPower, gatePercent: fed > 0 ? Int((open / fed * 100).rounded()) : 0, looks: looks,
                lookMsP50: stats.lookMsP50, lookMsP90: stats.lookMsP90,
                stage2Percent: Int((Double(looks * stats.lookMsP50) / 10 / passed).rounded()), buffers: readings.buffers - last.readings.buffers,
                zeroBuffers: readings.zeroBuffers - last.readings.zeroBuffers, out: readings.out, otherAudio: readings.otherAudio,
                memoryMB: vitals.memoryMB, wakes: max(0, stats.wakes - last.stats.wakes), state: state)))
            let failures = max(0, stats.failures - failuresSeen)
            failuresSeen = max(failuresSeen, stats.failures)
            // iOS can hand an app exact zeros for its microphone, for hours. Nothing is heard then, so the alarm stays where it is.
            let heard = readings.buffers - last.readings.buffers, zeros = readings.zeroBuffers - last.readings.zeroBuffers
            guard heard <= 0 || zeros < heard || failures > 0 else { return }
            pulse(looks: looks, failures: failures)
        }
    }

    /// The microphone is live, and this is what the detector did since the heartbeat before.
    private func pulse(looks: Int = 0, failures: Int = 0, _ fault: StandbyFault = .looksFailed) {
        if failures > 0 { report(.error(fault, at: .detector)) }
        send(.beat(StandbyPulse(every: deps.beatEvery ?? tuning.beatEvery, looks: looks, failures: failures)))
    }
}

private extension BridgeCapabilities {
    var standbyDiagnosticsV2: Bool { features.contains("standby_diagnostics_v2") }
}

// MARK: teaching it his voice

/// A detector that can also spell one take: nil for silence, and for words that cannot be a wake phrase.
protocol WakeSpelling: WakeDetecting {
    func spell(_ samples: [Float]) async -> String?
}

/// He says the phrase five times and the phone learns how the wake model spells it in his voice (section 7). One take a
/// tap, and a take ends by itself. A take reads the microphone Standby holds; while Standby is off the same engine is
/// armed for the lesson and let go of after it. Nothing listens for the phrase meanwhile, so saying it starts nothing.
/// What a take sounded like is in memory until it is spelled. The spelling stays on this phone and is never logged.
@MainActor @Observable
final class StandbyTeacher {
    /// Good takes: those that taught it something, and those it knew already.
    nonisolated static let goal = 5

    enum Stage: Equatable, Sendable { case closed, opening, ready, recording, spelling, done, stopped(Problem) }

    /// Why a lesson could not start or go on.
    enum Problem: Error, CaseIterable, Sendable { case phrase, microphoneOff, modelMissing, busy, model, microphone }

    private(set) var stage = Stage.closed
    /// What the take before gave. After a refused one he says it again.
    private(set) var last: WakeEnrollment.Outcome?
    /// The spelling of each good take, in order.
    private(set) var takes: [String]

    @ObservationIgnored private let center: StandbyCenter
    @ObservationIgnored private var source: StandbyCenter.LessonSource?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var limit: (any VoiceTimer)?
    /// "Teach again": what it knew stays until the first good take, so a lesson he leaves at once costs nothing.
    private var afresh = false
    @ObservationIgnored private var changed = false

    fileprivate init(_ center: StandbyCenter) {
        self.center = center
        takes = center.settings.takes
    }

    /// Opens the microphone once for all takes, because opening it can click in his music. Goes on where he stopped, or
    /// starts over once he had all five.
    func begin() {
        guard !isOpen else { return }
        (stage, last, afresh) = (.opening, nil, takes.count >= Self.goal)
        work = Task { [weak self, center] in
            do {
                let source = try await center.openLesson { self?.stage == .opening }
                guard let self, stage == .opening else { return }
                (self.source, stage) = (source, .ready)
            } catch {
                guard let self, stage == .opening else { return }
                end(.stopped(error as? Problem ?? .model))
            }
        }
    }

    /// He tapped: what he says next is the take.
    func take() {
        guard stage == .ready, let source else { return }
        stage = .recording
        let from = source.ring.head
        limit = center.after(WakeTakeEnd.longest + 1.5) { [weak self] in self?.end(.stopped(.microphone)) }
        work = Task { [weak self] in
            let said = await Self.record(source.ring, from: from)
            guard let self, stage == .recording else { return }
            limit?.cancel()
            guard let said else { return end(.stopped(.microphone)) }
            stage = .spelling
            let heard = await source.spell(said.samples)
            guard stage == .spelling else { return }
            judge(heard, spoke: said.spoke)
        }
    }

    /// He leaves the screen or the app. What he taught it stays.
    func close() { if isOpen { end(.closed) } else { stage = .closed } }

    /// He deletes a spelling: every take that gave it goes, and he can say those again.
    func forget(_ spelling: String) {
        keep(takes.filter { $0 != spelling })
        if stage == .done { stage = .closed }
        if !isOpen { apply() }
    }

    /// He typed another phrase. What it learned belongs to the old one, unless only capitals or marks are different.
    func change(phrase: String) {
        close()
        let same = WakeText.normalize(phrase) == WakeText.normalize(center.settings.phrase)
        center.settings.phrase = phrase
        if !same { (last, afresh) = (nil, false); keep([]) }
        changed = true
        apply()
    }

    /// The microphone is on, or about to be.
    var isOpen: Bool { [.opening, .ready, .recording, .spelling].contains(stage) }

    /// The takes of this lesson: none yet when he teaches it again.
    var shown: [String] { afresh && isOpen ? [] : takes }

    private func judge(_ heard: String?, spoke: Bool) {
        let before = afresh ? [] : takes
        let outcome = WakeEnrollment.outcome(phrase: center.settings.phrase, known: before, heard: heard, spoke: spoke)
        last = outcome
        stage = .ready
        guard let spelling = outcome.spelling else { return }
        afresh = false
        keep(before + [spelling])
        if takes.count >= Self.goal { end(.done) }
    }

    private func keep(_ takes: [String]) {
        let known = center.settings.variants
        center.settings.takes = takes
        self.takes = takes
        changed = changed || center.settings.variants != known
    }

    private func apply() {
        if changed { center.phraseChanged() }
        changed = false
    }

    private func end(_ stage: Stage) {
        work?.cancel()
        limit?.cancel()
        (work, limit, source) = (nil, nil, nil)
        self.stage = stage
        center.closeLesson(before: apply)
    }

    /// Nil when the microphone went away before the take was over.
    private nonisolated static func record(_ ring: StandbyRing, from index: Int64) async -> (samples: [Float], spoke: Bool)? {
        var end = WakeTakeEnd(), samples: [Float] = []
        for await piece in ring.stream(from: index) {
            samples += piece
            if end.add(piece) { return (samples, end.spoke) }
        }
        return nil
    }
}

extension StandbyListener {
    /// Nil too from a detector that cannot spell.
    fileprivate func spell(_ samples: [Float]) async -> String? { await (detector as? any WakeSpelling)?.spell(samples) }
}

extension StandbyCenter {
    /// For the teaching screen, which keeps it. It touches nothing before `begin()`.
    func makeTeacher() -> StandbyTeacher { StandbyTeacher(self) }

    /// What holds Standby up though nothing is missing. It starts by itself when that is over.
    var waitsFor: StandbyState.Pause? {
        guard machine.microphone == .closed else { return nil }
        return machine.inCall ? .call : machine.borrowed ? .borrowerBusy : nil
    }

    /// What a lesson reads from: the microphone's audio and the model that spells it.
    fileprivate struct LessonSource {
        let ring: StandbyRing
        let spell: ([Float]) async -> String?
    }

    fileprivate var settings: StandbySettings { deps.settings }

    fileprivate func after(_ seconds: Double, _ action: @escaping @MainActor () -> Void) -> any VoiceTimer {
        deps.clock.schedule(afterMs: Int(seconds * 1_000), action)
    }

    /// Standby's own microphone and model when it has them, so there is never a second input and no session call.
    /// `wanted` turns false once he has left.
    fileprivate func openLesson(wanted: @escaping () -> Bool) async throws -> LessonSource {
        deps.audio.watch()  // it says so when a call is on already
        if let problem = lessonProblem { throw problem }
        send(.teaching(true))
        while state == .arming, wanted() { try await Task.sleep(for: .milliseconds(20)) }
        guard wanted() else { throw CancellationError() }
        switch state {
        case .off, .failed: return try await armForLesson(wanted)
        case .paused(.borrowerBusy):
            guard let ring, let listener else { throw StandbyTeacher.Problem.microphone }
            return LessonSource(ring: ring) { await listener.spell($0) }
        case .arming, .listening, .conversation, .paused: throw StandbyTeacher.Problem.busy
        }
    }

    private var lessonProblem: StandbyTeacher.Problem? {
        if !deps.checks.phraseUsable() { return .phrase }
        if !deps.checks.microphoneAllowed() { return .microphoneOff }
        if !deps.checks.wakeModelsInstalled() { return .modelMissing }
        return machine.inCall || machine.borrowed || state == .conversation ? .busy : nil
    }

    /// Standby is off. The model comes first, so that the orange dot is on for the takes only. Until the lesson closes,
    /// `ring` is the lesson's: the state machine has the microphone closed and arms nothing.
    private func armForLesson(_ wanted: () -> Bool) async throws -> LessonSource {
        guard let detector = deps.makeDetector() as? any WakeSpelling else { throw StandbyTeacher.Problem.model }
        do { try await detector.prepare(deps.settings.phrases, tuning: tuning.wake) } catch { throw StandbyTeacher.Problem.model }
        guard wanted() else { throw CancellationError() }
        if let problem = lessonProblem { throw problem }
        let ring = StandbyRing()
        self.ring = ring
        let fault = await deps.audio.arm(deps.settings.recipe(from: tuning)) { _ = ring.append($0) }
        if fault != nil { throw StandbyTeacher.Problem.microphone }
        return LessonSource(ring: ring) { await detector.spell($0) }
    }

    /// `apply` takes what he taught before anything listens again.
    fileprivate func closeLesson(before apply: () -> Void) {
        if machine.microphone == .closed, let ring {
            ring.close()
            self.ring = nil
            deps.stopBorrowers()  // as in every disarm: whoever borrowed the session meanwhile stops before it goes
            deps.audio.disarm()
        }
        apply()
        send(.teaching(false))
    }
}
