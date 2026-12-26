import Foundation

/// The wake phrase in the Dynamic Island and on the Lock Screen (docs/system-surfaces.md). `StandbyIsland` decides from
/// facts, `StandbyIslandRunner` has it done in order. The phone here can refuse a card, be slow, hang, and end one itself.
@main @MainActor
struct StandbyIslandTests {
    typealias Card = StandbyActivityAttributes.ContentState
    typealias Phase = Card.Phase

    nonisolated static let start = Date(timeIntervalSince1970: 1_798_160_000)
    nonisolated static let hour = 3_600.0

    static func main() async {
        everyState()
        startsOnlyWithTheAppOpen()
        startingIsNotListening()
        words()
        heartbeatsMoveTheStaleDate()
        nothingToSayIsNotSaid()
        missedAtAnOpening()
        offAndFailedEndIt()
        oldOnesAreRenewed()
        eightHoursAway()
        aSwipeIsRespected()
        leftOver()
        refused()
        aTurnGoesFirst()
        randomWalkKeepsTheRules()
        await inOrder()
        await aPhoneThatSaysNo()
        await aPhoneThatHangs()
        await standbyIsTheSameWithoutIt()
        print("StandbyIsland: ok (every state, stale, renewal, eight hours, swipe, leftover, off, refused, 200,000 random steps, order, a phone that hangs)")
    }

    // MARK: what each state shows

    static let states: [(StandbyState, Phase?)] = [
        (.off, nil), (.arming, .starting), (.listening, .listening), (.conversation, .conversation), (.paused(.interrupted), .interrupted),
        (.paused(.call), .call), (.paused(.borrowerBusy), .borrowed), (.paused(.needsForeground), .stopped), (.failed(.audio), nil), (.failed(.detector), nil),
    ]

    static func everyState() {
        precondition(states.count == 4 + StandbyState.Pause.allCases.count + StandbyState.Failure.allCases.count)
        for (state, phase) in states {
            // The app is open and nothing is there yet.
            var fresh = Rig()
            fresh.on(.opened)
            fresh.on(.standby(state, holds: nil))
            if let phase {
                precondition(fresh.last == [.clear, .show(1, fresh.shown!)] && fresh.shown?.phase == phase, "\(state): \(fresh.last)")
            } else {
                precondition(fresh.last == [] && fresh.shown == nil, "\(state): \(fresh.last)")
            }
            // It listened and the app is away: the same card changes, or it goes.
            guard state != .listening else { continue }
            var away = Rig.listening()
            away.on(.closed)
            away.on(.standby(state, holds: nil))
            precondition(away.last == (phase == nil ? [.clear] : [.change(away.shown!)]) && away.shown?.phase == phase, "\(state): \(away.last)")
        }
        precondition(Set(states.compactMap(\.1)).union([.expired]) == Set(Phase.allCases), "a phase that no state leads to")
    }

    static func startsOnlyWithTheAppOpen() {
        for (state, phase) in states where phase != nil {
            var rig = Rig()
            rig.on(.standby(state, holds: 1_200))
            precondition(rig.last == [] && rig.shown == nil, "iOS takes no card from the background: \(state)")
            rig.on(.opened)
            precondition(rig.last == [.clear, .show(1, rig.shown!)] && rig.shown?.phase == phase, "each opening looks whether one is there: \(state)")
            precondition(rig.on(.closed) == [] && rig.on(.opened) == [.check(1)], "and one is enough")
        }
        // It started in the foreground and he left at once: what follows is an update.
        var quick = Rig()
        quick.on(.opened); quick.on(.standby(.arming, holds: nil)); quick.on(.closed)
        quick.on(.standby(.listening, holds: 1_200))
        precondition(quick.last == [.change(quick.shown!)] && quick.shown?.phase == .listening)
    }

    /// The microphone can be live and the detector not ready, and the detector can start again in the background.
    static func startingIsNotListening() {
        var rig = Rig.listening()
        rig.on(.closed)
        rig.on(.standby(.arming, holds: 1_200))
        precondition(rig.shown?.phase == .starting && !rig.shown!.words(stale: false).title.contains("Listening"))
    }

    /// Only a card that is listening says so, and no card that is out of date does.
    static func words() {
        var said: [String] = []
        for phase in Phase.allCases {
            for stale in [false, true] {
                let words = Card(phase: phase, at: start, until: nil).words(stale: stale)
                said.append(words.title); said.append(words.detail)
                precondition(words.title.hasPrefix("Listening") == (phase == .listening && !stale), "\(phase), stale \(stale): \(words.title)")
                if stale, phase != .stopped, phase != .expired {
                    precondition(words.title.contains("may have stopped") && words.detail.contains("Open Prometheus"), "\(phase): \(words)")
                }
            }
        }
        precondition(Card(phase: .stopped, at: start, until: nil).words(stale: true) == Card(phase: .stopped, at: start, until: nil).words(stale: false),
                     "it has stopped, that does not go out of date")
        for line in said {
            precondition(!line.isEmpty && line.count < 75 && !line.contains("\u{2014}"), line)
            for word in ["standby", "detector", "gateway", "bridge", "session"] { precondition(!line.lowercased().contains(word), line) }
        }
        // Whoever picks up the phone reads the Lock Screen, and could say the phrase. It is in no card, so iOS never gets it.
        let data = try! JSONEncoder().encode(Card(phase: .listening, at: start, until: start))
        let keys = (try! JSONSerialization.jsonObject(with: data) as! [String: Any]).keys
        precondition(Set(keys) == ["phase", "at", "until"], "\(keys)")
    }

    // MARK: out of date

    /// The stale date is the alarm's: two heartbeats ahead, moved by each one, whatever happens in between.
    static func heartbeatsMoveTheStaleDate() {
        var rig = Rig.listening(holds: 1_200)
        rig.on(.closed)
        precondition(rig.shown?.until == start + 1_200)
        for beat in 1...10 {
            rig.now += 600
            rig.on(.standby(.listening, holds: 1_200))
            precondition(rig.last == [.change(rig.shown!)] && rig.shown?.until == rig.now + 1_200 && rig.shown?.phase == .listening, "beat \(beat): \(rig.last)")
        }
        // A call takes the microphone, so no heartbeat follows. The card goes out of date when the notification comes, not later.
        let until = rig.shown?.until
        rig.now += 540
        rig.on(.standby(.paused(.call), holds: nil))
        precondition(rig.shown?.phase == .call && rig.shown?.until == until)
        precondition(!rig.shown!.isStale(rig.now + 659) && rig.shown!.isStale(rig.now + 660))
        // He was told that it has stopped. That stays true.
        rig.on(.standby(.paused(.needsForeground), holds: nil))
        precondition(rig.shown?.phase == .stopped && rig.shown?.until == nil && !rig.shown!.isStale(rig.now + 9 * hour))
        // iOS had the app asleep for hours with no word of it. The card that he gets at the next opening is out of date from its
        // first moment, until a heartbeat comes.
        var asleep = Rig.listening()
        asleep.on(.closed)
        asleep.now += 3 * hour
        asleep.on(.opened)
        precondition(asleep.last == [.clear, .show(2, asleep.shown!)] && asleep.shown!.isStale(asleep.now), "\(asleep.last)")
        asleep.on(.standby(.listening, holds: 1_200))
        precondition(asleep.last == [.change(asleep.shown!)] && !asleep.shown!.isStale(asleep.now + 1_199))
        // Another arming, whose first heartbeat is still to come: it does not start out of date, and it does not hold for ever.
        rig.now += 5 * hour / 60
        rig.on(.opened); rig.on(.standby(.arming, holds: nil))
        precondition(rig.shown?.phase == .starting && rig.shown?.until == rig.now + 1_200, "\(String(describing: rig.shown))")
        var first = Rig()
        first.on(.opened); first.on(.standby(.arming, holds: nil))
        precondition(first.shown?.until == start + 1_200, "\(String(describing: first.shown))")
        // His Mac asks for fewer heartbeats.
        rig.on(.standby(.listening, holds: 7_200))
        precondition(rig.shown?.until == rig.now + 7_200)
    }

    static func nothingToSayIsNotSaid() {
        var rig = Rig.listening()
        for event in [StandbyIsland.Event.closed, .standby(.listening, holds: nil), .refused(9), .gone(9, .swiped), .gone(9, .ended)] {
            precondition(rig.on(event) == [], "\(event)")
        }
        rig.now += 30
        precondition(rig.on(.standby(.listening, holds: nil)) == [], "the time alone is no news")
    }

    /// He opens the app, and iOS says that the card is not there. The app may have slept when it went.
    static func missedAtAnOpening() {
        var rig = Rig.listening()
        rig.on(.closed)
        rig.beats(minutes: 30)
        precondition(rig.on(.opened) == [.check(1)])
        var swiped = rig
        rig.on(.gone(1, .ended))
        precondition(rig.last == [.clear, .show(2, rig.shown!)] && rig.shown?.phase == .listening, "\(rig.last)")
        precondition(rig.on(.gone(2, .ended)) == [.clear] && rig.shown == nil, "one that goes as soon as it comes is not replaced at once: that could go on for ever")
        precondition(swiped.on(.gone(1, .swiped)) == [] && swiped.on(.closed) == [] && swiped.on(.opened) == [])
    }

    static func offAndFailedEndIt() {
        for state in [StandbyState.off, .failed(.audio), .failed(.detector)] {
            for open in [true, false] {
                var rig = Rig.listening()
                if !open { rig.on(.closed) }
                precondition(rig.on(.standby(state, holds: nil)) == [.clear] && rig.shown == nil)
                precondition(rig.on(.standby(state, holds: nil)) == [] && rig.on(.closed) == [] && rig.on(.opened) == [], "once, and none comes back")
                // On again: a new one, with a number of its own.
                rig.on(.standby(.arming, holds: nil))
                precondition(rig.last == [.clear, .show(2, rig.shown!)])
            }
        }
    }

    // MARK: eight hours

    static func oldOnesAreRenewed() {
        var rig = Rig.listening()
        rig.on(.closed)
        rig.beats(minutes: 50)
        precondition(rig.on(.opened) == [.check(1)], "50 minutes old: it stays")
        rig.on(.closed)
        rig.beats(minutes: 20)
        rig.on(.opened)
        precondition(rig.last == [.clear, .show(2, rig.shown!)] && rig.shown?.phase == .listening && rig.shown?.until == rig.now + 1_200, "\(rig.last)")
        // The new one has its own eight hours.
        rig.on(.closed)
        rig.beats(minutes: 7 * 60)
        precondition(rig.shown != nil && rig.number == 2)
        // The app stays open all day: nobody opens it, and the card is renewed all the same.
        var open = Rig.listening()
        open.beats(minutes: 24 * 60)
        precondition(open.shown?.phase == .listening && open.number == 4 && !open.log.contains { if case .close = $0 { return true } else { return false } }, "\(open.number)")
    }

    /// He does not open the app. A card that iOS ends keeps its last words for hours and nothing can change them any more. So
    /// it goes before that, with words that stay true, and Standby goes on.
    static func eightHoursAway() {
        var rig = Rig.listening()
        rig.on(.closed)
        rig.beats(minutes: 7 * 60 + 40)
        precondition(rig.shown?.phase == .listening && rig.shown!.until! <= start + 8 * hour)
        rig.beats(minutes: 10)
        guard case .close(let card)? = rig.last.first, rig.last.count == 1 else { preconditionFailure("\(rig.last)") }
        precondition(card.phase == .expired && card.at == rig.now && card.until == nil && rig.shown == nil && rig.now < start + 8 * hour)
        precondition(card.words(stale: false).title.hasPrefix("Wake phrase was on at ") && card.words(stale: false).detail.contains("Open Prometheus"))
        rig.log = []
        rig.beats(minutes: 3 * 60)
        for state in [StandbyState.conversation, .listening, .paused(.call), .paused(.interrupted), .listening] { rig.on(.standby(state, holds: nil)) }
        precondition(rig.log.isEmpty, "no card can start from here: \(rig.log)")
        var stopped = rig, failed = rig, turnedOff = rig
        rig.on(.opened)
        precondition(rig.last == [.clear, .show(2, rig.shown!)] && rig.shown?.phase == .listening, "the old one goes when the new one comes")
        // It said that the wake phrase was on. When that is over, so are the words.
        precondition(stopped.on(.standby(.paused(.needsForeground), holds: nil)) == [.clear] && stopped.on(.standby(.paused(.needsForeground), holds: nil)) == [])
        precondition(failed.on(.standby(.failed(.audio), holds: nil)) == [.clear] && turnedOff.on(.standby(.off, holds: nil)) == [.clear])

        // Any distance between heartbeats, as the Mac may set it: always before iOS, never with a promise past the limit.
        for every in [60.0, 600, 1_500, 3_600] {
            var other = Rig.listening(holds: 2 * every)
            other.on(.closed)
            while other.shown != nil {
                other.now += every
                other.on(.standby(.listening, holds: 2 * every))
                precondition(other.now < start + 8 * hour, "\(every)")
                if let until = other.shown?.until { precondition(until <= start + 8 * hour, "\(every)") }
            }
            precondition(other.now >= start + 8 * hour - 2 * every, "\(every): not much sooner either")
        }
        // A call over the eighth hour: no heartbeats, so iOS ends it. It had gone out of date long before. What is left of it is
        // taken away, because Standby may listen again. It is no swipe, whatever iOS calls it.
        for end in [StandbyIsland.End.ended, .swiped] {
            var call = Rig.listening()
            call.on(.closed); call.on(.standby(.paused(.call), holds: nil))
            call.now += 8 * hour
            precondition(call.on(.gone(1, end)) == [.clear] && call.shown == nil)
            precondition(call.on(.standby(.listening, holds: 1_200)) == [])
            call.on(.opened)
            precondition(call.last == [.clear, .show(2, call.shown!)])
        }
    }

    // MARK: he takes it away

    static func aSwipeIsRespected() {
        var rig = Rig.listening()
        rig.on(.closed)
        rig.beats(minutes: 60)
        precondition(rig.on(.gone(1, .swiped)) == [] && rig.shown == nil)
        rig.log = []
        rig.beats(minutes: 60)
        for state in [StandbyState.conversation, .listening, .paused(.call), .arming, .listening, .paused(.interrupted), .paused(.borrowerBusy), .arming, .listening] {
            rig.on(.standby(state, holds: nil)); rig.on(.opened); rig.on(.closed)
        }
        precondition(rig.log.isEmpty, "the detector starting again is no arming, and neither is the end of a call: \(rig.log)")
        // The next arming, after each state in which nothing was held.
        for state in [StandbyState.off, .failed(.audio), .failed(.detector), .paused(.needsForeground)] {
            var next = rig
            next.on(.standby(state, holds: nil)); next.on(.opened)
            precondition(next.log.isEmpty, "\(state): \(next.log)")
            next.on(.standby(.arming, holds: nil))
            precondition(next.last == [.clear, .show(2, next.shown!)], "\(state): \(next.last)")
        }
        // He turned Live Activities off in the Settings app, and on again. That was no swipe.
        var settings = Rig.listening()
        settings.on(.closed)
        precondition(settings.on(.gone(1, .ended)) == [.clear] && settings.shown == nil)
        settings.on(.opened)
        precondition(settings.last == [.clear, .show(2, settings.shown!)])
        // The app ended it itself, and iOS says so later: nobody swiped, and the next one is not taken for it.
        var own = Rig.listening()
        own.on(.standby(.off, holds: nil)); own.on(.gone(1, .swiped))
        own.on(.standby(.arming, holds: nil)); own.on(.gone(1, .swiped))
        precondition(own.shown?.phase == .starting && own.number == 2)
    }

    static func leftOver() {
        // The microphone of the process that made it is off. Whatever it says, it goes, before anything else is known.
        var rig = Rig()
        precondition(rig.on(.launched) == [.clear])
        precondition(rig.on(.closed) == [] && rig.on(.standby(.off, holds: nil)) == [])
        rig.on(.opened); rig.on(.standby(.arming, holds: nil))
        precondition(rig.last == [.clear, .show(1, rig.shown!)], "never two, also when one comes to light late")
    }

    static func refused() {
        var rig = Rig()
        rig.on(.opened); rig.on(.standby(.arming, holds: nil))
        precondition(rig.on(.refused(1)) == [] && rig.shown == nil, "not asked again at once")
        rig.on(.standby(.listening, holds: nil))
        precondition(rig.last == [.clear, .show(2, rig.shown!)], "with the app still open the next news tries again")
        rig.on(.refused(2)); rig.on(.closed)
        rig.log = []
        rig.beats(minutes: 60)
        precondition(rig.log.isEmpty, "not from the background")
        rig.on(.opened)
        precondition(rig.last == [.clear, .show(3, rig.shown!)])
        // The answer to an old request comes late.
        rig.on(.standby(.off, holds: nil)); rig.on(.standby(.arming, holds: nil)); rig.on(.refused(3))
        precondition(rig.shown != nil && rig.number == 4)
        // A refusal is no swipe.
        rig.on(.refused(4)); rig.on(.closed); rig.on(.opened)
        precondition(rig.number == 5)
    }

    static func aTurnGoesFirst() {
        typealias Rank = AgentActivityRank
        for phase in AgentActivityAttributes.ContentState.Phase.allCases {
            precondition(Rank.standby < Rank.of(phase) && (Rank.of(phase) == 100) == phase.needsYou, "\(phase)")
        }
    }

    // MARK: everything at once

    /// Any order of events: never two cards, "listening" only while Standby does, none started with the app away, and what is
    /// shown is what is so.
    static func randomWalkKeepsTheRules() {
        var random = Seeded(state: 20_261_225)
        for _ in 0..<400 {
            var rig = Rig(), standby = StandbyState.off, open = false
            rig.on(.launched)
            for step in 0..<500 {
                rig.now += [0, 1, 45, 600, 3_000][Int(random.next() % 5)]
                switch random.next() % 10 {
                case 0: open = true; rig.on(.opened)
                case 1, 2: open = false; rig.on(.closed)
                case 3: rig.on(.refused(rig.number))
                case 4: rig.on(.gone(rig.number, random.next() % 2 == 0 ? .swiped : .ended))
                default:
                    standby = random.next() % 3 == 0 ? states[Int(random.next() % UInt64(states.count))].0 : standby
                    rig.on(.standby(standby, holds: random.next() % 2 == 0 ? 1_200 : nil))
                }
                precondition(rig.cards <= 1, "step \(step): two cards")
                precondition(rig.shown == rig.onPhone, "step \(step): \(String(describing: rig.shown)) and on the phone \(String(describing: rig.onPhone))")
                precondition(rig.onPhone?.phase != .listening || standby == .listening, "step \(step)")
                precondition(rig.onPhone == nil || states.first { $0.0 == standby }!.1 == rig.onPhone!.phase, "step \(step): \(standby)")
                if rig.last.contains(where: { if case .show = $0 { return true } else { return false } }) { precondition(open, "step \(step)") }
                if [.off, .failed(.audio), .failed(.detector)].contains(standby) { precondition(rig.onPhone == nil && rig.lastWords == nil, "step \(step)") }
            }
        }
    }

    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// The island with a phone that does what it is asked, at once.
    struct Rig {
        var island = StandbyIsland(), now = start, log: [StandbyIsland.Effect] = []
        private(set) var last: [StandbyIsland.Effect] = [], number = 0
        /// What iOS shows: the card that can still change, how many there are, and the last words of one that has ended.
        private(set) var onPhone: Card?, cards = 0, lastWords: Card?
        var shown: Card? { island.shown }

        static func listening(holds: Double = 1_200) -> Rig {
            var rig = Rig()
            rig.on(.opened); rig.on(.standby(.arming, holds: nil)); rig.on(.standby(.listening, holds: holds))
            return rig
        }

        @discardableResult
        mutating func on(_ event: StandbyIsland.Event) -> [StandbyIsland.Effect] {
            switch event {
            case .refused(number), .gone(number, .swiped), .gone(number, .ended): (onPhone, cards) = (nil, 0)
            default: break
            }
            last = island.take(event, at: now)
            log += last
            for effect in last {
                switch effect {
                case .clear: (onPhone, cards, lastWords) = (nil, 0, nil)
                case .show(let number, let card): (onPhone, cards, self.number) = (card, cards + 1, number)
                case .change(let card): precondition(onPhone != nil, "nothing there to change"); onPhone = card
                case .close(let card): precondition(onPhone != nil); (onPhone, cards, lastWords) = (nil, 0, card)
                case .check(let number): precondition(number == self.number && onPhone != nil)
                }
            }
            return last
        }

        /// Heartbeats every ten minutes while it listens.
        mutating func beats(minutes: Int) {
            for _ in 0..<minutes / 10 { now += 600; on(.standby(.listening, holds: 1_200)) }
        }
    }
}

// MARK: having it done

extension StandbyIslandTests {
    /// Notes what it is asked, each call at its beginning and its end. A slow one lets later calls overtake it, if nobody keeps the order.
    final class Phone: StandbyCards, @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = [], watchers: [@MainActor @Sendable (StandbyIsland.End) -> Void] = []
        var refuses = false, hangs = false, slow: [Duration] = []
        /// How the card went while the app slept. It hears of that only when it asks.
        var missed: StandbyIsland.End?
        private var held: [CheckedContinuation<Void, Never>] = []

        var log: [String] { lock.withLock { entries } }
        var waiting: Int { lock.withLock { held.count } }
        private func note(_ text: String) { lock.withLock { entries.append(text) } }
        func release() { hangs = false; lock.withLock { defer { held = [] }; return held }.forEach { $0.resume() } }
        @MainActor func gone(_ end: StandbyIsland.End) { lock.withLock { watchers }.last?(end) }

        private func take() async {
            precondition(pthread_main_np() == 0, "ActivityKit can take its time, and the microphone's calls come from the main thread")
            if hangs { await withCheckedContinuation { one in lock.withLock { held.append(one) } } }
            let wait = lock.withLock { slow.isEmpty ? nil : slow.removeFirst() }
            if let wait { try? await Task.sleep(for: wait) }
        }

        func clear() async { await take(); note("clear") }
        func show(_ card: Card, gone: @escaping @MainActor @Sendable (StandbyIsland.End) -> Void) async -> Bool {
            await take()
            note(refuses ? "refused" : "show \(card.phase)")
            if !refuses { lock.withLock { watchers.append(gone) } }
            return !refuses
        }
        func change(_ card: Card) async { await take(); note("\(card.phase)") }
        func close(_ card: Card) async { await take(); note("close \(card.phase)") }
        func check() async -> StandbyIsland.End? { await take(); note("check"); defer { missed = nil }; return missed }
    }

    @MainActor final class Desk {
        let phone = Phone(), time = Time()
        var now = start
        private(set) var runner: StandbyIslandRunner!
        init() {
            let allowance = StandbyAllowance(begin: { [time] in time.begin($0) }, end: { [time] in time.end($0) })
            runner = StandbyIslandRunner(phone, allowance: allowance, now: { [unowned self] in now })
        }
        func wait(_ line: Int = #line, until done: () -> Bool) async {
            for _ in 0..<4_000 { if done() { return }; try? await Task.sleep(for: .microseconds(500)) }
            preconditionFailure("line \(line): still waiting. \(phone.log)")
        }
        func settle() async { for _ in 0..<20 { await Task.yield(); try? await Task.sleep(for: .microseconds(300)) } }
    }

    @MainActor final class Time {
        private(set) var held: Set<Int> = [], begun = 0
        private var handlers: [Int: @MainActor () -> Void] = [:]
        func begin(_ expired: @escaping @MainActor () -> Void) -> Int? { begun += 1; held.insert(begun); handlers[begun] = expired; return begun }
        func end(_ task: Int) { precondition(held.remove(task) != nil, "given back twice"); handlers[task] = nil }
        func expire() { handlers.values.forEach { $0() } }
    }

    /// "Listening" must not overtake "paused", however long iOS takes for one of them.
    static func inOrder() async {
        let desk = Desk()
        desk.phone.slow = [30, 20, 0, 15, 0, 5, 0].map { .milliseconds($0) }
        desk.runner.take(.launched); desk.runner.take(.opened)
        for state in [StandbyState.arming, .listening, .paused(.call), .listening, .paused(.interrupted), .paused(.needsForeground)] {
            desk.runner.take(.standby(state, holds: state == .listening ? 1_200 : nil))
        }
        precondition(desk.time.held.count == 1, "the app may be about to be suspended, so time for this is asked for at once")
        let expected = ["clear", "clear", "show starting", "listening", "call", "listening", "interrupted", "stopped"]
        await desk.wait { desk.phone.log.count == expected.count }
        precondition(desk.phone.log == expected, "\(desk.phone.log)")
        await desk.wait { desk.time.held.isEmpty }
        // He opens the app, it listens again, he leaves and swipes the card away.
        desk.runner.take(.standby(.arming, holds: nil)); desk.runner.take(.standby(.listening, holds: 1_200)); desk.runner.take(.closed)
        await desk.wait { desk.phone.log.suffix(2) == ["starting", "listening"] }
        desk.phone.gone(.swiped)
        desk.runner.take(.standby(.paused(.call), holds: nil)); desk.runner.take(.standby(.listening, holds: 1_200)); desk.runner.take(.opened)
        await desk.settle()
        precondition(desk.phone.log.count == expected.count + 2, "\(desk.phone.log.suffix(2))")
        desk.runner.take(.standby(.off, holds: nil)); desk.runner.take(.standby(.arming, holds: nil))
        await desk.wait { desk.phone.log.last == "show starting" }
        // It went while the app slept. The next opening finds out and brings another one.
        desk.now += 600
        desk.runner.take(.standby(.listening, holds: 1_200)); desk.runner.take(.closed)
        desk.phone.missed = .ended
        desk.runner.take(.opened)
        await desk.wait { desk.phone.log.suffix(4) == ["listening", "check", "clear", "show listening"] }
        await desk.wait { desk.time.held.isEmpty }
    }

    static func aPhoneThatSaysNo() async {
        let desk = Desk()
        desk.phone.refuses = true
        desk.runner.take(.opened); desk.runner.take(.standby(.arming, holds: nil))
        await desk.wait { desk.phone.log == ["clear", "refused"] }
        await desk.settle()
        precondition(desk.phone.log.count == 2 && desk.time.held.isEmpty, "asked once: \(desk.phone.log)")
        desk.runner.take(.closed); desk.runner.take(.standby(.listening, holds: 1_200))
        await desk.settle()
        precondition(desk.phone.log.count == 2)
        desk.phone.refuses = false
        desk.runner.take(.opened)
        await desk.wait { desk.phone.log.last == "show listening" }
    }

    /// iOS does not answer at all. The app goes on, and gives back the time it asked for.
    static func aPhoneThatHangs() async {
        let desk = Desk()
        desk.phone.hangs = true
        desk.runner.take(.opened); desk.runner.take(.standby(.arming, holds: nil))
        await desk.wait { desk.phone.waiting == 1 }
        for _ in 0..<50 { desk.runner.take(.standby(.listening, holds: 1_200)); desk.now += 600; desk.runner.take(.standby(.paused(.call), holds: nil)) }
        await desk.settle()
        precondition(desk.phone.log.isEmpty && desk.phone.waiting == 1 && desk.time.held.count == 1)
        desk.time.expire()
        precondition(desk.time.held.isEmpty)
        desk.phone.release()
        await desk.wait { desk.phone.log.last == "call" }
        await desk.settle()
        precondition(desk.phone.log.last == "call" && desk.time.held.isEmpty, "what it says in the end is what is so")
    }

    /// The center makes the same calls in the same order whether the card is refused, hangs or was never built in. Each state is
    /// told after the microphone's calls of that moment, so those cannot wait for it.
    static func standbyIsTheSameWithoutIt() async {
        var logs: [[String]] = []
        for kind in ["none", "shown", "refused", "hangs"] {
            let desk = Desk(), microphone = Microphone(), clock = ManualClock()
            desk.phone.refuses = kind == "refused"
            desk.phone.hangs = kind == "hangs"
            let suite = "StandbyIslandTests-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(true, forKey: "hm.standby.enabled")
            var states: [StandbyState] = [], heard: [StandbyIsland.Event] = []
            var deps = StandbyDependencies(
                audio: microphone, settings: StandbySettings(defaults: defaults), clock: clock, reporter: StandbyReporter(post: { nil }),
                makeDetector: { ScriptedWakeDetector(events: []) },
                capabilities: { BridgeCapabilities(features: ["standby_v1"], deviceID: "phone", manageDevices: false) },
                tuning: { Data() }, converse: { _ in })
            if kind != "none" {
                deps.island = { event in
                    heard.append(event)
                    microphone.log.append("(card)")
                    desk.runner.take(event)
                }
            }
            let center = StandbyCenter(deps)
            center.onTransition = { states.append($0) }
            func wait(_ state: StandbyState, _ line: Int = #line) async { await desk.wait(line) { center.state == state } }
            center.appPhase(.active)
            await wait(.listening)
            // The date of the card is the alarm's: two heartbeats of the Mac's ten minutes.
            precondition(kind == "none" || heard.contains(.standby(.arming, holds: 1_200)) && heard.contains(.standby(.listening, holds: 1_200)), "\(heard)")
            center.appPhase(.background)
            let before = microphone.log.count
            microphone.onEvent?(.interruption(StandbyNotice(kind: .began)))
            precondition(microphone.log.dropFirst(before) == (kind == "none" ? ["halt"] : ["halt", "(card)"]), "\(kind): \(microphone.log)")
            microphone.onEvent?(.interruption(StandbyNotice(kind: .ended)))
            await wait(.listening)
            microphone.lost = true
            microphone.onEvent?(.interruption(StandbyNotice(kind: .began)))
            microphone.onEvent?(.interruption(StandbyNotice(kind: .ended)))
            await wait(.paused(.needsForeground))
            microphone.lost = false
            center.appPhase(.active)
            await wait(.listening)
            center.setEnabled(false)
            precondition(center.state == .off)
            logs.append(microphone.log.filter { $0 != "(card)" } + states.map(\.name))
            if kind == "shown" {
                await desk.wait { desk.phone.log.last == "clear" }
                await desk.settle()
                precondition(desk.phone.log == ["clear", "show starting", "listening", "interrupted", "listening", "interrupted", "stopped", "check", "starting", "listening", "clear"],
                             "\(desk.phone.log)")
                precondition(heard.filter { $0 == .opened }.count == 2 && heard.contains(.closed), "\(heard)")
            }
            if kind == "hangs" { desk.phone.release() }
        }
        precondition(Set(logs).count == 1 && logs[0].filter { $0 == "arm" }.count == 2, "\(logs)")
    }

    @MainActor final class Microphone: StandbyAudio {
        var onEvent: ((StandbyAudioEvent) -> Void)?
        var onFault: ((StandbyFault, StandbyFault.Site) -> Void)?
        let readings = StandbyReadings()
        var log: [String] = [], lost = false

        func watch() {}
        func checkCall() {}
        func checkRoute() {}
        func arm(_ recipe: StandbyRecipe, samples: @escaping @Sendable ([Float]) -> Void) async -> StandbyFault? { log.append("arm"); return nil }
        func resume(_ plan: StandbyResumePlan, more: Bool) async -> StandbyTry {
            log.append("resume")
            return lost ? StandbyTry(hopeless: .categoryLost) : plan.run(more: more, now: { 0 }) { _ in nil }
        }
        func restart() async -> StandbyFault? { log.append("restart"); return nil }
        func halt() { log.append("halt") }
        func disarm() { log.append("disarm") }
    }
}
