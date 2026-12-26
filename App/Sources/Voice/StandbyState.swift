import Foundation

/// What Standby is doing, as the screens and the diagnostics name it (docs/voice/STANDBY.md, section 6).
enum StandbyState: Equatable, Sendable {
    enum Pause: String, CaseIterable, Sendable {
        case interrupted, call, needsForeground = "needs_foreground", borrowerBusy = "borrower"
    }
    enum Failure: String, CaseIterable, Sendable { case audio, detector }

    case off, arming, listening, conversation, paused(Pause), failed(Failure)

    /// Armed means Standby has a claim on the app's audio session.
    var isArmed: Bool {
        switch self {
        case .off, .failed: return false
        case .arming, .listening, .conversation, .paused: return true
        }
    }

    var name: String {
        switch self {
        case .off: return "off"
        case .arming: return "arming"
        case .listening: return "listening"
        case .conversation: return "conversation"
        case .paused: return "paused"
        case .failed: return "failed"
        }
    }
}

/// What is missing before Standby can arm, in the order he would settle it, with the plain line a screen can show.
enum StandbyNeed: String, CaseIterable, Sendable {
    case signIn, unreachable, bridge, phrase, microphone, voiceModels, wakeModels, aiConsent

    var text: String {
        switch self {
        case .signIn: return "Sign in to your Mac first."
        case .unreachable: return "Your Mac isn’t answering. The wake phrase turns on when it does."
        case .bridge: return "Your Mac’s bridge doesn’t offer the wake phrase."
        case .phrase: return "This wake phrase can’t be used. Choose another one."
        case .microphone: return "Prometheus needs the microphone. Allow it in the Settings app."
        case .voiceModels: return "Voice mode’s speech models aren’t on this iPhone yet."
        case .wakeModels: return "The wake phrase models aren’t on this iPhone yet."
        case .aiConsent: return "Allow this chat’s AI provider first. Its next message asks you."
        }
    }
}

enum StandbyArmReason: String, CaseIterable, Sendable { case user, foreground, intent }

enum StandbyDisarm: String, CaseIterable, Sendable { case user, signedOut = "signed_out", gateway, notReady = "not_ready", failed }

/// One heartbeat: the microphone delivers and the detector answers. `every`: seconds until the next one is due. The counts
/// are since the one before: looks that worked, and looks whose inference threw.
struct StandbyPulse: Equatable, Sendable {
    var every = 600.0
    var looks = 0, failures = 0
}

/// The one notification that speaks when Standby no longer can: "Wake phrase stopped listening." While it runs, each
/// heartbeat moves it on. When iOS has suspended or ended the app nothing does, and it comes by itself (section 6).
enum StandbyAlarm: Equatable, Sendable {
    /// Due so many seconds from now, in place of the one that was set.
    case set(after: Double)
    case ring
    /// Take back the one he got.
    case clear
    /// Neither set nor shown.
    case off
}

/// Everything that can happen to Standby. A number names the request an answer belongs to, so a late one is ignored.
enum StandbyEvent: Equatable, Sendable {
    /// How one try to get the microphone back ended (P4).
    enum Resume: Equatable, Sendable {
        case ok
        /// iOS did not activate the session, so no engine started. `held`: something else still has the microphone.
        case refused(held: Bool)
        /// The session is active and the engine did not start. While the app is not active an interruption gets `of` of these.
        case notStarted(of: Int)
        /// No try from here can work, because the session lost its category (P2).
        case hopeless
    }

    case turnedOn, turnedOff, appActive, appNotActive
    /// Something he needed may be settled: signed in, a permission given, a model downloaded, the Mac back.
    case recheck
    case ready(Int), notReady(Int, StandbyNeed)
    case armed(Int), armFailed(Int, notActive: Bool), detectorReady(Int), detectorFailed(Int)
    case interruptionBegan, interruptionEnded, callBegan, callEnded, borrowerBegan, borrowerEnded
    case routeChanged, mediaReset
    /// Times are seconds on any clock that only runs forward.
    case stalled(at: Double), engineStopped(at: Double)
    case restartDue(Int), restarted(Int, ok: Bool)
    case resumeDue(Int, step: Int), resumed(Int, step: Int, Resume)
    /// The quiet tries while iOS has not said that an interruption is over (P4).
    case retryDue(Int), retried(Int, Resume)
    case wake(WakeEvent), conversationEnded, signedOut, gatewayChanged
    /// He teaches it his voice (`StandbyTeacher`), or is done.
    case teaching(Bool)
    case beat(StandbyPulse)
}

enum StandbyEffect: Equatable, Sendable {
    /// Look at everything Standby needs; answer `ready` or `notReady`.
    case check(Int)
    /// Category, activation, base hold, input, then the detector. Only ever asked for while the app is active (P1, P2).
    case arm(Int, StandbyArmReason)
    /// He opened the app while armed: fetch the tuning and see that Standby is still allowed.
    case refresh(Int)
    case feed(Bool)
    /// The detector fails every look: get it ready from the start. Answer `detectorReady` or `detectorFailed`.
    case prepare(Int)
    /// Stop the input and leave the session as it is.
    case halt
    case resume(Int, step: Int)
    /// `at`: seconds after this climb's first attempt.
    case resumeLater(Int, step: Int, at: Double)
    /// The same try as `resume`, of which a refusal is not worth telling.
    case retry(Int), retryLater(Int, after: Double)
    /// Ask iOS whether he still is on the phone. Answer `callEnded` if he is not.
    case checkCall
    case restart(Int), restartLater(Int, after: Double)
    case checkRoute
    case converse(WakeEvent)
    /// Say that the wake phrase is paused, or take that back.
    case notice(Bool)
    case alarm(StandbyAlarm)
    /// Ask iOS for time while no input keeps the app running.
    case stayAwake(Bool)
    /// The microphone cannot come back before he opens the app: end the audio streams, forget what was heard and drop
    /// the detector. The base hold stays.
    case letGo
    case disarm(StandbyDisarm)
}

/// The rules of section 6 and P1 to P4 and P8 as one pure function. The state is worked out from the facts below, so
/// two events in either order end in the same place.
struct StandbyMachine: Equatable, Sendable {
    /// `lost`: iOS took the microphone or it stopped, and it may come back in place. `gone`: only opening the app helps.
    enum Microphone: Equatable, Sendable { case closed, opening, live, lost, gone }

    /// P4's retries, in seconds after the first attempt.
    static let ladder: [Double] = [0.3, 1, 3, 10, 30]
    /// iOS does not always say that an interruption is over. Meanwhile, seconds between one quiet try and the next (P4).
    static let retryEvery = 60.0
    /// An engine that ran this long since its last restart counts as steady again (P8).
    static let steadySeconds = 10.0

    private(set) var enabled = false, appActive = false, inCall = false, borrowed = false
    /// The takes read the microphone and nothing listens for the phrase, so saying it wakes nothing. Nothing arms or
    /// disarms by itself meanwhile: with Standby off the lesson has the engine.
    private(set) var teaching = false
    private(set) var microphone = Microphone.closed
    private(set) var need: StandbyNeed?
    /// The request the current arming answers to.
    private(set) var arming = 0
    private var detectorReady = false, conversing = false, noticed = false
    /// A heartbeat found only failed looks and the detector was made ready again. Until a look works it is not to be trusted.
    private var deaf = false
    private var failure: StandbyState.Failure?
    private var reason = StandbyArmReason.foreground
    private var serial = 0
    private var checking: Int?, climbing: Int?, restarting: Int?
    /// The quiet try that waits or runs while an interruption has no end.
    private var retrying: Int?
    /// The step of the climb that waits for its time. Nil while a try runs.
    private var waiting: Int?
    /// The ladder starts over once the try that runs now has failed.
    private var again = false
    /// A recommendation has started this climb's ladder over already.
    private var prompted = false
    /// iOS took the microphone. Otherwise the engine failed by itself, and its starts are not counted.
    private var interrupted = false
    /// The tries of this interruption that ended with an active session and no engine, while the app was not active.
    private var failedStarts = 0
    private var restarts = 0, lastRestart: Double?

    /// An alarm may be set on this phone. As long as he counts on Standby and was not told that it stopped, one is.
    private var alarmed: Bool
    /// The Mac took Standby away, or the sign-in: he is told once, not after every visit to the app.
    private var withdrawn = false
    private var beatEvery: Double

    /// `alarmed`: one may be set from before the app was last ended.
    init(alarmed: Bool = false, beatEvery: Double = 600) { (self.alarmed, self.beatEvery) = (alarmed, beatEvery) }

    var state: StandbyState {
        switch microphone {
        case .closed: return failure.map(StandbyState.failed) ?? .off
        case .opening: return .arming
        case .lost: return .paused(inCall ? .call : .interrupted)
        case .gone: return .paused(.needsForeground)
        case .live:
            if inCall { return .paused(.call) }
            if !detectorReady { return .arming }
            if conversing { return .conversation }
            return borrowed || teaching ? .paused(.borrowerBusy) : .listening
        }
    }

    static func reduce(_ machine: Self, _ event: StandbyEvent) -> (Self, [StandbyEffect]) {
        var next = machine
        var effects = next.apply(event)
        let (was, now) = (machine.state == .listening, next.state == .listening)
        if was, !now { effects.insert(.feed(false), at: 0) }
        if now, !was {
            if next.noticed { next.noticed = false; effects.append(.notice(false)) }
            effects.append(.feed(true))
        }
        return (next, effects)
    }

    private mutating func apply(_ event: StandbyEvent) -> [StandbyEffect] {
        switch event {
        case .turnedOn:
            enabled = true
            return look(.user)
        case .turnedOff:
            enabled = false
            return close(.user)
        case .signedOut: return close(.signedOut)
        case .gatewayChanged: return close(.gateway)
        case .appActive:
            appActive = true
            let call: [StandbyEffect] = inCall ? [.checkCall] : []
            switch microphone {
            case .closed, .gone: return call + look(.foreground)
            case .opening, .live: return call + [.refresh(arming)]
            case .lost: return inCall ? call : startOver()
            }
        case .appNotActive:
            appActive = false
            return []
        case .recheck: return look(.foreground)
        case .ready(let id):
            guard id == checking else { return [] }
            (checking, need) = (nil, nil)
            guard mayArm else { return [] }
            (failure, microphone, arming) = (nil, .opening, nextID())
            return [.arm(arming, reason)]
        case .notReady(let id, let missing): return notReady(id, missing)
        case .armed(let id):
            guard id == arming, microphone == .opening else { return [] }
            (microphone, restarts, lastRestart, prompted) = (.live, 0, nil, false)
            return []
        case .armFailed(let id, let notActive):
            guard id == arming, microphone == .opening else { return [] }
            return notActive ? close(.failed) : fail(.audio, aloud: !appActive)
        case .detectorReady(let id):
            guard id == arming, holds else { return [] }
            detectorReady = true
            return []
        case .detectorFailed(let id):
            guard id == arming, holds else { return [] }
            return fail(.detector, aloud: deaf || !appActive)
        case .interruptionBegan: return lose()
        case .interruptionEnded:
            // No waiting for iOS's shouldResume hint: a mixable session may resume without it (P4).
            guard microphone == .lost, !inCall else { return look(.foreground) }
            guard climbing != nil else { return climb() }
            // Once a climb: should iOS answer each refusal with a recommendation, that must not make a loop (P8).
            guard !prompted else { return [] }
            prompted = true
            return startOver()
        case .callBegan:
            (inCall, climbing, retrying, interrupted, failedStarts) = (true, nil, nil, true, 0)
            // No engine starts while he talks. A start or a restart under way is taken up again after the call.
            return microphone == .opening || microphone == .lost || restarting != nil ? lose() : []
        case .callEnded:
            guard inCall else { return [] }
            inCall = false
            return microphone == .lost ? climb() : look(.foreground)
        case .borrowerBegan:
            borrowed = true
            return []
        case .borrowerEnded:
            guard borrowed else { return [] }
            borrowed = false
            return look(.foreground)
        case .routeChanged: return microphone == .live ? [.checkRoute] : []
        case .mediaReset:
            // Every audio object is dead. The first attempt tells whether the session kept its category.
            let effects = lose(interrupted: false)
            guard microphone == .lost, !inCall else { return effects }
            return effects.filter { $0 == .halt || $0 == .stayAwake(true) } + climb()
        case .stalled(let at), .engineStopped(let at): return restart(at)
        case .restartDue(let id): return id == restarting ? [.restart(id)] : []
        case .restarted(let id, let ok):
            guard id == restarting else { return [] }
            restarting = nil
            if ok { return [.stayAwake(false)] }
            (microphone, interrupted, failedStarts) = (.lost, false, 0)
            return climb()
        case .resumeDue(let id, let step):
            guard id == climbing, step == waiting else { return [] }
            waiting = nil
            return [.resume(id, step: step)]
        case .resumed(let id, let step, let result): return resumed(id, step, result)
        case .retryDue(let id):
            guard id == retrying else { return [] }
            return inCall ? [.checkCall] + waitForTheEnd() : [.retry(id)]
        case .retried(let id, let result):
            guard id == retrying else { return [] }
            switch result {
            case .ok: return regained()
            case .refused, .hopeless: return waitForTheEnd()
            case .notStarted where inCall: return waitForTheEnd()
            case .notStarted:
                // iOS gave the session back without a word, so the interruption is over. This was the first try after it.
                let climb = beginClimb()
                return [.stayAwake(true)] + resumed(climb, 0, result)
            }
        case .wake(let wake):
            guard state == .listening else { return [] }
            conversing = true
            return [.converse(wake)]
        case .conversationEnded:
            conversing = false
            return []
        case .teaching(let on):
            guard teaching != on else { return [] }
            teaching = on
            return on ? [] : look(.foreground)
        case .beat(let pulse): return beat(pulse)
        }
    }

    /// Only a look that works shows that the detector does. A quiet room shows nothing.
    private mutating func beat(_ pulse: StandbyPulse) -> [StandbyEffect] {
        guard holds else { return [] }
        (alarmed, withdrawn, beatEvery) = (true, false, pulse.every)
        if pulse.looks > 0 { deaf = false }
        guard pulse.looks == 0, pulse.failures > 0 else { return (state == .listening ? [.alarm(.clear)] : []) + [setAlarm] }
        if deaf { return fail(.detector, aloud: true) }
        (deaf, detectorReady) = (true, false)
        return [setAlarm, .prepare(arming)]
    }

    // MARK: arming

    /// Holds the session, whether or not the input runs.
    private var holds: Bool { microphone == .opening || microphone == .live || microphone == .lost }

    /// P1: only in the foreground. Not under a call, and not under voice mode or the recorder, which own the session then.
    private var mayArm: Bool { enabled && appActive && !inCall && !borrowed && !teaching && !holds }

    /// Starts a look at what Standby needs. A newer look replaces an older one, so an answer is never out of date.
    private mutating func look(_ why: StandbyArmReason) -> [StandbyEffect] {
        guard mayArm else { return [] }
        let id = nextID()
        (checking, reason) = (id, why)
        // He may leave before it listens, or the Mac may never answer.
        return [.check(id)] + (alarmed && !withdrawn ? [setAlarm] : [])
    }

    private var setAlarm: StandbyEffect { .alarm(.set(after: 2 * beatEvery)) }

    private mutating func notReady(_ id: Int, _ missing: StandbyNeed) -> [StandbyEffect] {
        // Off, or waiting for him to open the app: either way it ends as off, with the reason. Or something was withdrawn
        // while armed. That is not acted on while he talks or records: the next opening looks again.
        let armed = id != checking
        guard !armed || id == arming && holds && !borrowed && !teaching && !conversing else { return [] }
        let effects = close(.notReady)
        need = missing
        if missing == .bridge || missing == .signIn { withdrawn = true }
        return effects + (armed && alarmed && !appActive ? [.alarm(.ring)] : [])
    }

    /// He turned it off himself: then the alarm goes too. After anything else it stays until he is told.
    private mutating func close(_ why: StandbyDisarm) -> [StandbyEffect] {
        let wasOpen = microphone != .closed
        (microphone, detectorReady, conversing, deaf) = (.closed, false, false, false)
        (checking, climbing, restarting, retrying, failure, need) = (nil, nil, nil, nil, nil, nil)
        var effects: [StandbyEffect] = wasOpen ? [.disarm(why)] : []
        if noticed { noticed = false; effects.append(.notice(false)) }
        if alarmed, why == .user || why == .signedOut || why == .gateway { alarmed = false; effects.append(.alarm(.off)) }
        return effects
    }

    /// `aloud`: he is told at once. With the app open the screen says it, and the alarm of this visit stays set.
    private mutating func fail(_ why: StandbyState.Failure, aloud: Bool) -> [StandbyEffect] {
        let effects = close(.failed)
        failure = why
        return effects + (aloud && alarmed ? [.alarm(.ring)] : [])
    }

    // MARK: getting the microphone back (P4, P8)

    /// `interrupted`: iOS took it, for another app or for a call.
    private mutating func lose(interrupted: Bool = true) -> [StandbyEffect] {
        switch microphone {
        case .opening, .live:
            (microphone, restarting, self.interrupted, failedStarts) = (.lost, nil, interrupted, 0)
            // Time first: with no input nothing else keeps the app running.
            return [.stayAwake(true), .halt] + waitForTheEnd()
        case .lost where climbing != nil:
            // Taken again in the middle of the climb: an interruption of its own, with time and tries of its own.
            (climbing, self.interrupted, failedStarts) = (nil, interrupted, 0)
            return [.stayAwake(true)] + waitForTheEnd()
        case .lost: return [.stayAwake(true)] + (retrying == nil ? waitForTheEnd() : [])
        case .closed, .gone: return []
        }
    }

    /// Nothing is tried while he is on the phone. But iOS may leave out the end of a call too, so each time that is asked.
    private mutating func waitForTheEnd() -> [StandbyEffect] {
        let id = nextID()
        (climbing, retrying, prompted) = (nil, id, false)
        return [.retryLater(id, after: Self.retryEvery)]
    }

    private mutating func climb() -> [StandbyEffect] { [.stayAwake(true), .resume(beginClimb(), step: 0)] }

    private mutating func beginClimb() -> Int {
        let id = nextID()
        (climbing, retrying, waiting, again) = (id, nil, nil, false)
        return id
    }

    /// Something new says that the microphone may be free, so the ladder starts over. Never with two tries at once: an engine
    /// that is starting is not replaced by a second one.
    private mutating func startOver() -> [StandbyEffect] {
        guard climbing != nil, waiting == nil else { return climb() }
        again = true
        return []
    }

    private mutating func regained() -> [StandbyEffect] {
        (microphone, restarts, lastRestart, climbing, retrying, prompted) = (.live, 0, nil, nil, nil, false)
        // He was told that it stopped, which took the alarm away. From here on it has to speak for the next time.
        return [.stayAwake(false)] + (noticed && alarmed ? [setAlarm] : [])
    }

    /// Another try follows one that ended with an active session and no engine: the app is open, or it was no interruption, or
    /// this one has such tries left.
    func startsAgain(after step: Int, of limit: Int) -> Bool {
        (again || step < Self.ladder.count) && (appActive || !interrupted || failedStarts + 1 < limit)
    }

    private mutating func resumed(_ id: Int, _ step: Int, _ result: StandbyEvent.Resume) -> [StandbyEffect] {
        guard id == climbing, waiting == nil else { return [] }
        switch result {
        case .ok: return regained()
        case .hopeless: return giveUp()
        case .notStarted(let limit):
            guard startsAgain(after: step, of: limit) else { return giveUp() }
            if !appActive { failedStarts += 1 }
        case .refused: break
        }
        if again { return climb() }
        if step < Self.ladder.count {
            waiting = step + 1
            return [.resumeLater(id, step: step + 1, at: Self.ladder[step])]
        }
        // Something still has the microphone, so the interruption is not over, whatever iOS said. He is told, and the quiet
        // tries go on: iOS may recommend to resume yet.
        if result == .refused(held: true), !appActive { return waitForTheEnd() + [.stayAwake(false)] + tellHim() }
        return giveUp()
    }

    private mutating func giveUp() -> [StandbyEffect] {
        (microphone, detectorReady, conversing, climbing) = (.gone, false, false, nil)
        return [.letGo, .stayAwake(false)] + (appActive ? look(.foreground) : tellHim())
    }

    /// Once, until it listens again. It takes the alarm's place.
    private mutating func tellHim() -> [StandbyEffect] {
        defer { noticed = true }
        return (noticed ? [] : [.notice(true)]) + (alarmed ? [.alarm(.off)] : [])
    }

    /// The first restart is at once, because iOS suspends an app with no input within seconds (P3). One that follows
    /// soon after the last waits 1, 2, 4 ... 30 s (P8).
    private mutating func restart(_ now: Double) -> [StandbyEffect] {
        guard microphone == .live else { return [] }
        if inCall { return lose() }
        guard restarting == nil else { return [] }
        if let lastRestart, now - lastRestart >= Self.steadySeconds { restarts = 0 }
        let wait = restarts == 0 ? 0 : min(30, pow(2, Double(restarts - 1)))
        let id = nextID()
        (restarting, restarts, lastRestart) = (id, min(restarts + 1, 10), now + wait)
        return wait == 0 ? [.restart(id)] : [.stayAwake(true), .restartLater(id, after: wait)]
    }

    private mutating func nextID() -> Int { serial += 1; return serial }
}

// MARK: the Dynamic Island

/// What Standby shows in the Dynamic Island and on the Lock Screen (docs/system-surfaces.md): one Live Activity, here "the
/// card", that says what `StandbyState` says. iOS starts one only while the app is open and ends it after eight hours.
struct StandbyIsland: Equatable, Sendable {
    typealias Card = StandbyActivityAttributes.ContentState

    /// How a card went that the app did not end: he took it away, or iOS did.
    enum End: Equatable, Sendable { case swiped, ended }

    enum Event: Equatable, Sendable {
        /// A new process. The microphone of the one before it is off.
        case launched
        case opened, closed
        /// `holds`: the alarm was just set to so many seconds from now, two heartbeats.
        case standby(StandbyState, holds: Double?)
        /// About the card of that number: iOS did not take it, or it is not there any more.
        case refused(Int), gone(Int, End)
    }

    enum Effect: Equatable, Sendable {
        /// Take away every card there is, an earlier launch's and a closed one's too.
        case clear
        case show(Int, Card)
        case change(Card)
        /// End it, with last words that stay on the Lock Screen for some hours.
        case close(Card)
        /// Ask iOS whether it is still there. Answer `gone` if not.
        case check(Int)
    }

    /// iOS ends a card after so many seconds. From then on nothing can change what it says, so the app is a little sooner.
    static let eightHours = 8 * 3_600.0, ahead = 60.0
    /// How long a new arming may take to its first heartbeat.
    static let firstBeat = 1_200.0

    /// iOS's eight hours, or less for a test.
    private let lasts: Double

    private(set) var shown: Card?
    private var state = StandbyState.off
    /// When the alarm would ring. What is shown is not to be trusted from then on.
    private var until: Date?
    private var number = 0, began = Date.distantPast
    private var open = false, swiped = false
    /// A closed card may be on the Lock Screen. It says that the wake phrase was on.
    private var lastWords = false

    init(lasts: Double = Self.eightHours) { self.lasts = lasts }

    mutating func take(_ event: Event, at now: Date) -> [Effect] {
        switch event {
        case .launched: return [.clear]
        case .opened:
            open = true
            guard shown != nil else { return update(now) }
            // One that is an hour old is replaced. So without opening the app he has a card for seven hours at least.
            return now < began + lasts / 8 ? [.check(number)] : start(now)
        case .closed:
            open = false
            return []
        case .standby(let next, let holds):
            if Self.goesOn(next), !Self.goesOn(state) { (swiped, until) = (false, now + Self.firstBeat) }
            if let holds { until = now + holds }
            state = next
            // The heartbeat after this one would be too late to change it.
            if shown != nil, Card.Phase(next) != nil, let holds, now + holds / 2 > limit { return open ? start(now) : close(now) }
            return update(now)
        case .refused(let id):
            if id == number { shown = nil }  // the next news with the app open, or the next opening, tries again
            return []
        case .gone(let id, let end):
            guard id == number, shown != nil else { return [] }
            shown = nil
            swiped = end == .swiped && now < limit
            if swiped { return [] }
            // What iOS left of it on the Lock Screen may be wrong by now. One that went in its first minute is not replaced at once,
            // or that could go on for ever.
            return open && now > began + 60 ? start(now) : [.clear]
        }
    }

    private var limit: Date { began + lasts - Self.ahead }

    /// It listens, or will again without him. An arming comes from the other states, and ends what a swipe meant.
    private static func goesOn(_ state: StandbyState) -> Bool { state.isArmed && state != .paused(.needsForeground) }

    private func card(_ now: Date) -> Card? {
        guard let phase = Card.Phase(state) else { return nil }
        return Card(phase: phase, at: now, until: phase == .stopped ? nil : until.map { min($0, began + lasts) })
    }

    private mutating func update(_ now: Date) -> [Effect] {
        guard let card = card(now) else { return clear() }
        guard let last = shown else {
            if open, !swiped { return start(now) }
            return Self.goesOn(state) ? [] : clear()
        }
        if card.phase == last.phase, card.until == last.until { return [] }
        shown = card
        return [.change(card)]
    }

    private mutating func start(_ now: Date) -> [Effect] {
        (number, began, lastWords) = (number + 1, now, false)
        shown = card(now)
        return [.clear] + (shown.map { [.show(number, $0)] } ?? [])
    }

    private mutating func close(_ now: Date) -> [Effect] {
        (shown, lastWords) = (nil, true)
        return [.close(Card(phase: .expired, at: now, until: nil))]
    }

    private mutating func clear() -> [Effect] {
        defer { (shown, lastWords) = (nil, false) }
        return shown != nil || lastWords ? [.clear] : []
    }
}

extension StandbyActivityAttributes.ContentState.Phase {
    /// Nil when Standby has nothing to show.
    init?(_ state: StandbyState) {
        switch state {
        case .off, .failed: return nil
        case .arming: self = .starting
        case .listening: self = .listening
        case .conversation: self = .conversation
        case .paused(.call): self = .call
        case .paused(.interrupted): self = .interrupted
        case .paused(.borrowerBusy): self = .borrowed
        case .paused(.needsForeground): self = .stopped
        }
    }
}
