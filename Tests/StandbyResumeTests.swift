import Foundation

/// The way back after an interruption (docs/voice/STANDBY.md, P4), call by call: the app's own plan, state machine and center,
/// with a phone that answers from a script. It shows which calls are made, in which order, when, and when he is told. It
/// cannot show what iOS answers in the background: only his phone does. The driver's half is in StandbyDriverTests.
@main @MainActor
struct StandbyResumeTests {
    static func main() async {
        await cleanResume()
        await heldThenFree()
        await heldToTheEnd()
        await activationRefused()
        await startRefused()
        await buildOneOhOne()
        await quietTries()
        await heOpensTheApp()
        await anEngineThatFailedByItself()
        print("StandbyResume: ok (order, ladder, starts, notice; activate_first and engine_first)")
    }

    static let ladder = [0, 300, 1_000, 3_000, 10_000, 30_000]
    static let what = StandbyFault(code: 2_003_329_396), held = StandbyFault(code: 561_017_449), refused = StandbyFault(code: 560_557_684)

    static func cleanResume() async {
        let rig = await Rig.interrupted()
        await rig.ends()
        precondition(rig.phone.calls == ["0 activate", "0 start"], "the session first, then one engine: \(rig.phone.calls)")
        precondition(rig.center.state == .listening && rig.notices.isEmpty && rig.phone.others == ["arm", "halt"], "\(rig.phone.others)")
        await rig.pass(seconds: 120)
        precondition(rig.phone.calls.count == 2, "and nothing after it")
    }

    static func heldThenFree() async {
        // '!pri': something still has the microphone. No engine starts until the activation is good.
        let rig = await Rig.interrupted()
        rig.phone.activate = [held, held, held, nil]
        await rig.ends()
        await rig.pass(seconds: 5)
        precondition(rig.phone.calls == ["0 activate !pri", "300 activate !pri", "1000 activate !pri", "3000 activate", "3000 start"], "\(rig.phone.calls)")
        precondition(rig.center.state == .listening && rig.notices.isEmpty)

        // iOS recommends to resume while the ladder waits for its 10 s: the activation is tried at that moment.
        let hint = await Rig.interrupted()
        hint.phone.activate = [held, held, held, held, nil]
        await hint.ends()
        await hint.pass(seconds: 5)
        hint.phone.onEvent?(.interruptionEnded)
        await hint.pass(seconds: 1)
        precondition(hint.phone.calls.suffix(3) == ["3000 activate !pri", "5000 activate", "5000 start"], "\(hint.phone.calls)")
        precondition(hint.center.state == .listening)

        // A recommendation in answer to every refusal must not become a loop (P8): the ladder starts over once.
        let echo = await Rig.interrupted()
        echo.phone.activate = [held]
        echo.phone.onRefusal = { [unowned echo] in echo.phone.onEvent?(.interruptionEnded) }
        await echo.ends()
        await echo.pass(seconds: 29)
        precondition(echo.phone.calls.count == 6 && echo.phone.calls.prefix(2) == ["0 activate !pri", "0 activate !pri"], "\(echo.phone.calls)")
    }

    static func heldToTheEnd() async {
        let rig = await Rig.interrupted()
        rig.phone.activate = [held]
        await rig.ends()
        await rig.pass(seconds: 29)
        precondition(rig.notices.isEmpty)
        await rig.pass(seconds: 2)
        precondition(rig.phone.calls == ladder.map { "\($0) activate !pri" }, "\(rig.phone.calls)")
        precondition(rig.center.state == .paused(.interrupted) && rig.notices == [true], "still taken, and he is told")
        // Whenever iOS recommends it after that, the activation is tried again.
        await rig.pass(seconds: 9)
        rig.phone.activate = [nil]
        rig.phone.onEvent?(.interruptionEnded)
        await rig.pass(seconds: 1)
        precondition(rig.phone.calls.suffix(2) == ["40000 activate", "40000 start"], "\(rig.phone.calls)")
        precondition(rig.center.state == .listening && rig.notices == [true, false])
    }

    static func activationRefused() async {
        for fault in [refused, what] {
            let rig = await Rig.interrupted()
            rig.phone.activate = [fault]
            await rig.ends()
            await rig.pass(seconds: 60)
            precondition(rig.phone.calls == ladder.map { "\($0) activate \(fault.fourCC!)" }, "activation only: \(rig.phone.calls)")
            precondition(rig.center.state == .paused(.needsForeground) && rig.notices == [true])
        }
    }

    /// The activation is good and the engine does not start. After the last start he is told in the same moment.
    static func startRefused() async {
        for starts in 1...6 {
            for deactivation in StandbyResumePlan.Deactivation.allCases {
                let rig = await Rig.interrupted(#"{"resume_starts":\#(starts),"resume_deactivate":"\#(deactivation.rawValue)"}"#)
                rig.phone.start = [what]
                await rig.ends()
                await rig.pass(seconds: 60)
                let wanted = (0..<starts).flatMap { step in
                    ["activate", "start what"].map { "\(ladder[step]) \($0)" }
                        + (deactivation == .afterFailedStart && step + 1 < starts ? ["\(ladder[step]) deactivate"] : [])
                }
                precondition(rig.phone.calls == wanted, "\(starts) \(deactivation): \(rig.phone.calls)")
                precondition(rig.center.state == .paused(.needsForeground) && rig.notices == [true] && rig.toldAt == [ladder[starts - 1]],
                             "\(starts): told \(rig.toldAt) ms after the end")
            }
        }
        // With nothing from the Mac: three starts, no deactivation.
        let rig = await Rig.interrupted()
        rig.phone.start = [what]
        await rig.ends()
        await rig.pass(seconds: 60)
        precondition(rig.phone.calls.count == 6 && rig.toldAt == [1_000] && !rig.phone.calls.contains { $0.hasSuffix("deactivate") })
        // The second start works.
        let second = await Rig.interrupted()
        second.phone.start = [what, nil]
        await second.ends()
        await second.pass(seconds: 60)
        precondition(second.phone.calls == ["0 activate", "0 start what", "300 activate", "300 start"] && second.center.state == .listening && second.notices.isEmpty)
        // Refused activations before it cost no start.
        let mixed = await Rig.interrupted(#"{"resume_starts":2}"#)
        (mixed.phone.activate, mixed.phone.start) = ([held, held, held, nil], [what])
        await mixed.ends()
        await mixed.pass(seconds: 60)
        precondition(mixed.phone.calls.suffix(4) == ["3000 activate", "3000 start what", "10000 activate", "10000 start what"] && mixed.toldAt == [10_000], "\(mixed.phone.calls)")
    }

    /// `engine_first` is what build 101 did, and with six starts it is that to the last call.
    static func buildOneOhOne() async {
        let good = await Rig.interrupted(#"{"resume_order":"engine_first"}"#)
        await good.ends()
        precondition(good.phone.calls == ["0 start"] && good.center.state == .listening)
        let rig = await Rig.interrupted(#"{"resume_order":"engine_first","resume_starts":6}"#)
        rig.phone.start = [what]
        await rig.ends()
        await rig.pass(seconds: 60)
        precondition(rig.phone.calls == ladder.flatMap { ["\($0) start what", "\($0) activate", "\($0) start what"] }, "\(rig.phone.calls)")
        precondition(rig.toldAt == [30_000])
        let taken = await Rig.interrupted(#"{"resume_order":"engine_first","resume_starts":1}"#)
        (taken.phone.start, taken.phone.activate) = ([what], [held])
        await taken.ends()
        await taken.pass(seconds: 31)
        precondition(taken.phone.calls == ladder.flatMap { ["\($0) start what", "\($0) activate !pri"] }, "\(taken.phone.calls)")
    }

    /// iOS never says that it is over. One activation a minute, and an engine only once that is good.
    static func quietTries() async {
        for works in [true, false] {
            let rig = await Rig.interrupted()
            (rig.phone.activate, rig.phone.start) = ([held, held, nil], [works ? nil : what])
            rig.mark()
            await rig.pass(seconds: 178)
            precondition(rig.phone.calls == ["60000 activate !pri", "120000 activate !pri"] && rig.notices.isEmpty, "\(rig.phone.calls)")
            await rig.pass(seconds: 60)
            let after = Array(rig.phone.calls.dropFirst(2))
            if works {
                precondition(after == ["180000 activate", "180000 start"] && rig.center.state == .listening)
            } else {  // the session was free, so the interruption is over: the ladder goes on from here, and ends as it does after a word from iOS
                precondition(after == [180_000, 180_300, 181_000].flatMap { ["\($0) activate", "\($0) start what"] } && rig.toldAt == [181_000], "\(after)")
            }
        }
    }

    static func heOpensTheApp() async {
        // While a try runs: it is not replaced, so there is one engine and not two.
        let rig = await Rig.interrupted()
        rig.phone.holds = true
        await rig.ends()
        rig.center.appPhase(.active)
        await rig.settle()
        rig.phone.release()
        await rig.pass(seconds: 60)
        precondition(rig.phone.calls == ["0 activate", "0 start"] && rig.center.state == .listening, "\(rig.phone.calls)")
        // Between two tries: at once. The starts are not counted now, and after the ladder it arms from the beginning.
        let late = await Rig.interrupted(#"{"resume_starts":6}"#)
        late.phone.start = [what]
        await late.ends()
        await late.pass(seconds: 5)
        late.mark()
        late.center.appPhase(.active)
        await late.pass(seconds: 31)
        precondition(late.phone.calls == ladder.flatMap { ["\($0) activate", "\($0) start what"] } && late.phone.others.last == "arm" && late.notices.isEmpty, "\(late.phone.calls), \(late.phone.others)")
    }

    /// The engine stopped and no other app was in it: nothing says that iOS forbids the start, so all of the ladder is used.
    static func anEngineThatFailedByItself() async {
        let rig = await Rig.listening(#"{"resume_starts":1}"#)
        rig.phone.start = [what]
        rig.mark()
        rig.phone.onEvent?(.engineStopped)
        await rig.pass(seconds: 60)
        precondition(rig.phone.calls == ladder.flatMap { ["\($0) activate", "\($0) start what"] } && rig.toldAt == [30_000], "\(rig.phone.calls)")
    }
}

// MARK: the phone and the rest of the app

extension StandbyResumeTests {
    /// Each call of a try takes the next answer for its kind, and the last answer stays.
    @MainActor final class Phone: StandbyAudio {
        var onEvent: ((StandbyAudioEvent) -> Void)?
        var onFault: ((StandbyFault, StandbyFault.Site) -> Void)?
        var readings = StandbyReadings(out: .speaker, input: .micBuiltIn, rate: 48_000)
        var activate: [StandbyFault?] = [nil], start: [StandbyFault?] = [nil]
        var calls: [String] = [], others: [String] = []
        var onRefusal: (() -> Void)?
        var holds = false
        var from = 0
        private var waiting: CheckedContinuation<Void, Never>?
        private let clock: ManualClock
        init(_ clock: ManualClock) { self.clock = clock }

        func resume(_ plan: StandbyResumePlan, more: Bool) async -> StandbyTry {
            if holds { await withCheckedContinuation { waiting = $0 } }
            let done = plan.run(more: more, now: { 0 }) { call in
                let fault = answer(call)
                calls.append("\(clock.nowMs - from) \(call.rawValue)" + (fault.map { " " + ($0.fourCC ?? "\($0.code)") } ?? ""))
                return fault
            }
            if done.fault != nil { onRefusal?() }
            return done
        }

        func release() { holds = false; waiting?.resume(); waiting = nil }

        private func answer(_ call: StandbyResumePlan.Call) -> StandbyFault? {
            func next(_ answers: inout [StandbyFault?]) -> StandbyFault? { answers.count > 1 ? answers.removeFirst() : answers[0] }
            switch call {
            case .activate: return next(&activate)
            case .start: return next(&start)
            case .deactivate: return nil
            }
        }

        func watch() {}
        func arm(_ recipe: StandbyRecipe, samples: @escaping @Sendable ([Float]) -> Void) async -> StandbyFault? { others.append("arm"); return nil }
        func restart() async -> StandbyFault? { others.append("restart"); return StandbyResumeTests.what }
        func checkCall() {}
        func checkRoute() {}
        func halt() { others.append("halt") }
        func disarm() { others.append("disarm") }
    }

    @MainActor final class Rig {
        let clock = ManualClock(), phone: Phone
        private(set) var center: StandbyCenter!
        private(set) var notices: [Bool] = []
        /// When he was told, in milliseconds after `mark`.
        private(set) var toldAt: [Int] = []
        private let suite = "StandbyResumeTests-" + UUID().uuidString

        private init(_ tuning: String) {
            phone = Phone(clock)
            let defaults = UserDefaults(suiteName: suite)!
            defaults.set(true, forKey: "hm.standby.enabled")
            var deps = StandbyDependencies(
                audio: phone, settings: StandbySettings(defaults: defaults), clock: clock, reporter: StandbyReporter(post: { { _ in } }),
                makeDetector: { ScriptedWakeDetector(events: []) },
                capabilities: { BridgeCapabilities(features: ["standby_v1", "standby_config_v1"], deviceID: "phone", manageDevices: false) },
                tuning: { Data(#"{"v":1,"tuning":\#(tuning)}"#.utf8) }, converse: { _ in })
            deps.notice = { [unowned self] on in
                notices.append(on)
                if on { toldAt.append(clock.nowMs - phone.from) }
            }
            center = StandbyCenter(deps)
        }

        deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

        /// Listening with another app in front.
        static func listening(_ tuning: String = "{}") async -> Rig {
            let rig = Rig(tuning)
            rig.center.appPhase(.active)
            for _ in 0..<4_000 where rig.center.state != .listening { try? await Task.sleep(for: .microseconds(500)) }
            await rig.settle()
            precondition(rig.center.state == .listening)
            rig.center.appPhase(.background)
            return rig
        }

        /// iOS has just taken the microphone.
        static func interrupted(_ tuning: String = "{}") async -> Rig {
            let rig = await listening(tuning)
            rig.phone.onEvent?(.interruptionBegan)
            precondition(rig.center.state == .paused(.interrupted))
            return rig
        }

        /// iOS says that the interruption is over. The calls are timed from here.
        func ends() async {
            await pass(seconds: 2)
            mark()
            phone.onEvent?(.interruptionEnded)
            await settle()
        }

        func mark() { (phone.from, phone.calls) = (clock.nowMs, []) }

        func settle() async { for _ in 0..<20 { await Task.yield(); try? await Task.sleep(for: .microseconds(300)) } }

        func pass(seconds: Double) async {
            await settle()
            for _ in 0..<Int((seconds * 10).rounded()) {
                clock.advance(by: 100)
                for _ in 0..<12 { await Task.yield() }
            }
            await settle()
        }
    }
}
