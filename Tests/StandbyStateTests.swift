import Foundation

/// The Standby state machine against contract section 6 and the platform rules P1 to P4 and P8 (docs/voice/STANDBY.md).
/// The recipe, the session plan, the stall meter and the settings keys have their own suite, StandbyRecipeTests.
@main
struct StandbyStateTests {
    static func main() {
        armsOnlyWhenActiveAndReady()
        saysWhatIsMissing()
        armsByItselfWhenTheAppOpens()
        interruptionResumesInPlace()
        interruptionWithoutAnEnd()
        ladderThenOneNotice()
        whatEachEndOfATryMeans()
        calls()
        disarmsForHimSignOutAndGateway()
        neverLetsGoWhileArmed()
        restartsBackOff()
        borrowers()
        wakeAndConversation()
        teachingHasTheMicrophone()
        notReadyWhileArmed()
        mediaServicesReset()
        alarmMovesWithTheHeartbeat()
        alarmOnceAndNeverBoth()
        detectorThatFailsEveryLook()
        randomWalkKeepsTheRules()
        print("StandbyState: ok (section 6, P1 to P4, P8, 300,000 random steps)")
    }

    // MARK: arming (section 6; P1, P2)

    static func armsOnlyWhenActiveAndReady() {
        var rig = Rig()
        precondition(rig.on(.appActive) == [], "nothing happens while the setting is off")
        rig.on(.appNotActive)
        precondition(rig.on(.turnedOn) == [] && rig.state == .off, "P1: turned on in the background waits for the app")
        rig.on(.appActive)
        let check = rig.check!
        precondition(rig.state == .off, "still off while it looks at what is needed")
        rig.on(.ready(check))
        precondition(rig.last == [.arm(rig.arm!, .foreground)] && rig.state == .arming)
        precondition(rig.on(.armed(rig.arm!)) == [] && rig.state == .arming, "the microphone is held, the detector is not ready")
        precondition(rig.on(.detectorReady(rig.arm!)) == [.feed(true)] && rig.state == .listening)
        precondition(rig.on(.ready(check)) == [], "an answer counts once")

        // He left while the check ran: P1 forbids activating now, and coming back looks again.
        var gone = Rig()
        gone.on(.appActive); gone.on(.turnedOn)
        let late = gone.check!
        gone.on(.appNotActive)
        precondition(gone.on(.ready(late)) == [] && gone.state == .off)
        gone.on(.appActive)
        precondition(gone.check != late)
        gone.on(.turnedOn); gone.on(.ready(gone.check!))
        precondition(gone.last == [.arm(gone.arm!, .user)], "the switch asked for this one")

        // The engine saw the app leave before the machine did: no failure, the next opening arms.
        var raced = Rig.arming()
        precondition(raced.on(.armFailed(raced.arm!, notActive: true)) == [.disarm(.failed)] && raced.state == .off)
        raced.on(.appActive)
        precondition(raced.check != nil)
    }

    static func saysWhatIsMissing() {
        for need in StandbyNeed.allCases {
            var rig = Rig()
            rig.on(.turnedOn); rig.on(.appActive)
            precondition(rig.on(.notReady(rig.check!, need)) == [] && rig.state == .off && rig.machine.need == need)
            precondition(!need.text.isEmpty)
            rig.on(.recheck)
            rig.on(.ready(rig.check!))
            precondition(rig.machine.need == nil && rig.state == .arming, "\(need) settled: arms without leaving the app")
        }
        precondition(Set(StandbyNeed.allCases.map(\.text)).count == StandbyNeed.allCases.count)
    }

    static func armsByItselfWhenTheAppOpens() {
        var failedAudio = Rig.arming(), failedDetector = Rig.arming()
        let paused = Rig.needsForeground()
        precondition(failedAudio.on(.armFailed(failedAudio.arm!, notActive: false)) == [.disarm(.failed)])
        failedDetector.on(.armed(failedDetector.arm!))
        precondition(failedDetector.on(.detectorFailed(failedDetector.arm!)) == [.disarm(.failed)])
        precondition(failedAudio.state == .failed(.audio) && failedDetector.state == .failed(.detector))
        precondition(paused.state == .paused(.needsForeground))
        for var rig in [failedAudio, failedDetector, paused] {
            rig.on(.appNotActive); rig.on(.appActive)
            rig.on(.ready(rig.check!))
            precondition(rig.last == [.arm(rig.arm!, .foreground)] && rig.state == .arming)
        }
        // Already armed: opening the app looks for new tuning and touches neither the session nor the engine.
        var armed = Rig.listening()
        armed.on(.appNotActive)
        precondition(armed.on(.appActive) == [.refresh(armed.arm!)] && armed.state == .listening)
    }

    // MARK: interruptions (P4)

    static func interruptionResumesInPlace() {
        var rig = Rig.listening()
        rig.on(.appNotActive)
        rig.on(.interruptionBegan)
        precondition(rig.last == [.feed(false), .stayAwake(true), .halt, .retryLater(rig.retry!, after: 60)])
        precondition(rig.state == .paused(.interrupted))
        precondition(rig.on(.interruptionBegan) == [.stayAwake(true)], "said again: time, and nothing else")
        rig.on(.interruptionEnded)  // carries no shouldResume: a mixable session does not wait for the hint
        precondition(rig.last == [.stayAwake(true), .resume(rig.ladder!, step: 0)])
        precondition(rig.on(.interruptionEnded) == [], "one ladder at a time")
        precondition(rig.on(.resumed(rig.ladder!, step: 0, .ok)) == [.stayAwake(false), .feed(true)] && rig.state == .listening)
        precondition(rig.on(.interruptionEnded) == [], "nothing to resume")

        // A second interruption during the climb stops it; its late result changes nothing.
        rig.on(.interruptionBegan); rig.on(.interruptionEnded)
        let old = rig.ladder!
        rig.on(.interruptionBegan)
        precondition(rig.on(.resumed(old, step: 0, .ok)) == [] && rig.state == .paused(.interrupted))
        precondition(rig.on(.resumeDue(old, step: 1)) == [])
        // No end was announced, but he opened the app: try now.
        rig.on(.appActive)
        precondition(rig.ladder != nil && rig.ladder != old)
    }

    /// iOS may never say that it is over: one quiet try a minute, for as long as it takes, and none while he talks.
    static func interruptionWithoutAnEnd() {
        var rig = Rig.listening()
        rig.on(.beat(StandbyPulse())); rig.on(.appNotActive); rig.on(.interruptionBegan)
        for minute in 1...100 {
            let id = rig.retry!
            precondition(rig.on(.retryDue(id)) == [.retry(id)] && rig.state == .paused(.interrupted), "minute \(minute)")
            rig.on(.retried(id, .refused(held: true)))
            precondition(rig.last == [.retryLater(rig.retry!, after: 60)] && rig.retry != id && rig.state == .paused(.interrupted),
                         "minute \(minute): it posts nothing, gives nothing up and sets nothing up anew (P1, P2): \(rig.last)")
            precondition(rig.on(.retryDue(id)) == [] && rig.on(.retried(id, .ok)) == [], "an old one counts for nothing")
        }
        let last = rig.retry!
        rig.on(.retryDue(last))
        precondition(rig.on(.retried(last, .ok)) == [.stayAwake(false), .feed(true)] && rig.state == .listening)
        precondition(rig.on(.retryDue(last)) == [] && rig.on(.interruptionEnded) == [], "nothing to resume")

        // What ends the wait, while the next try waits and while one runs. Only the ladder or nothing at all goes on from there.
        for running in [false, true] {
            let ends: [(StandbyEvent, StandbyState)] = [(.interruptionEnded, .paused(.interrupted)), (.appActive, .paused(.interrupted)),
                                                        (.turnedOff, .off), (.signedOut, .off), (.gatewayChanged, .off)]
            for (event, state) in ends {
                var rig = Rig.listening()
                rig.on(.appNotActive); rig.on(.interruptionBegan)
                let id = rig.retry!
                if running { rig.on(.retryDue(id)) }
                rig.on(event)
                precondition(rig.state == state && !rig.last.contains { if case .retryLater = $0 { return true } else { return false } }, "\(event): \(rig.last)")
                precondition(rig.on(.retryDue(id)) == [] && rig.on(.retried(id, .refused(held: true))) == [] && rig.on(.retried(id, .ok)) == [] && rig.state == state,
                             "\(event), running \(running)")
            }
        }
        // No try in any other state, and none is waiting there.
        for (name, start) in Rig.armed where name != "interrupted" {
            var rig = start
            precondition(rig.on(.retryDue(rig.retry ?? rig.recent(0))) == [], "\(name)")
        }
        // The call is over: that is said, so the ladder follows. A second interruption stops the ladder, and the wait begins again.
        var call = Rig.listening()
        call.on(.interruptionBegan); call.on(.callBegan); call.on(.callEnded)
        precondition(call.last == [.stayAwake(true), .resume(call.ladder!, step: 0)])
        call.on(.interruptionBegan)
        precondition(call.last == [.stayAwake(true), .retryLater(call.retry!, after: 60)] && call.on(.resumed(call.ladder!, step: 0, .failed)) == [])
        precondition(call.on(.retryDue(call.retry!)) == [.retry(call.retry!)])
        // On the phone nothing is tried. Each minute asks iOS whether he still is: it may leave out the end of a call while it
        // keeps the app suspended, and Standby would wait for it for good.
        for (name, events) in [("taken first", [StandbyEvent.interruptionBegan, .callBegan]), ("it rang first", [.callBegan, .interruptionBegan])] {
            var phone = Rig.listening()
            phone.on(.beat(StandbyPulse())); phone.on(.appNotActive)
            for event in events { phone.on(event) }
            for minute in 1...100 {
                guard let id = phone.retry else { preconditionFailure("\(name): nobody asks") }
                phone.on(.retryDue(id))
                precondition(phone.last == [.checkCall, .retryLater(phone.retry!, after: 60)] && phone.retry != id && phone.state == .paused(.call),
                             "\(name), minute \(minute): \(phone.last)")
                precondition(phone.on(.retryDue(id)) == [] && phone.on(.retried(id, .ok)) == [], "an old one counts for nothing")
            }
            phone.on(.callEnded)
            precondition(phone.last == [.stayAwake(true), .resume(phone.ladder!, step: 0)], "\(name): \(phone.last)")
        }
        // He opens the app: it asks at once, whatever Standby did when the phone rang.
        for (name, start) in Rig.armed + [("off", Rig())] {
            var rig = start
            rig.on(.callBegan); rig.on(.appNotActive)
            precondition(rig.on(.appActive).contains(.checkCall), "\(name): \(rig.last)")
            rig.on(.callEnded); rig.on(.appNotActive)
            precondition(!rig.on(.appActive).contains(.checkCall), "\(name): he is not on the phone")
        }
        // The microphone was taken while Standby was still starting: it comes back to what was being started.
        var early = Rig.arming()
        early.on(.interruptionBegan); early.on(.armed(early.arm!)); early.on(.detectorReady(early.arm!))
        early.on(.retryDue(early.retry!)); early.on(.retried(early.retry!, .ok))
        precondition(early.state == .listening)
    }

    static func ladderThenOneNotice() {
        var rig = Rig.listening()
        rig.on(.appNotActive)
        for round in 1...2 {
            rig.on(.interruptionBegan); rig.on(.interruptionEnded)
            let id = rig.ladder!
            for (step, at) in [0.3, 1, 3, 10, 30].enumerated() {
                precondition(rig.on(.resumed(id, step: step, .failed)) == [.resumeLater(id, step: step + 1, at: at)])
                precondition(rig.state == .paused(.interrupted))
                precondition(rig.on(.resumeDue(id, step: step + 1)) == [.resume(id, step: step + 1)])
            }
            rig.on(.resumed(id, step: 5, .failed))
            precondition(rig.last == [.letGo, .stayAwake(false), .notice(true)] && rig.state == .paused(.needsForeground), "round \(round)")
            precondition(rig.on(.interruptionBegan) == [] && rig.on(.interruptionEnded) == [], "nothing left to resume from here")
            // Failing again before it has listened stays quiet.
            rig.on(.appActive); rig.on(.ready(rig.check!)); rig.on(.armed(rig.arm!)); rig.on(.appNotActive)
            rig.on(.interruptionBegan); rig.on(.interruptionEnded)
            rig.on(.resumed(rig.ladder!, step: 0, .hopeless))
            precondition(rig.last == [.letGo, .stayAwake(false)] && rig.state == .paused(.needsForeground), "said once")
            // Listening again takes the notice back and allows the next one.
            rig.on(.appActive); rig.on(.ready(rig.check!)); rig.on(.armed(rig.arm!))
            precondition(rig.on(.detectorReady(rig.arm!)) == [.notice(false), .feed(true)] && rig.state == .listening)
            rig.on(.appNotActive)
        }
        // The same failure with the app open needs no notice: it arms again from the start.
        var open = Rig.listening()
        open.on(.interruptionBegan); open.on(.interruptionEnded)
        open.on(.resumed(open.ladder!, step: 0, .hopeless))
        precondition(open.last == [.letGo, .stayAwake(false), .check(open.check!)])
    }

    // MARK: calls

    static func calls() {
        // Declined before it took the audio: only the detector stopped, so only the detector starts again.
        var rig = Rig.listening()
        precondition(rig.on(.callBegan) == [.feed(false)] && rig.state == .paused(.call))
        precondition(rig.on(.callEnded) == [.feed(true)] && rig.state == .listening)
        // Answered: iOS interrupts. The end of the interruption can be told before the end of the call.
        rig.on(.appNotActive); rig.on(.callBegan)
        rig.on(.interruptionBegan)
        precondition(rig.last == [.stayAwake(true), .halt, .retryLater(rig.retry!, after: 60)] && rig.state == .paused(.call))
        precondition(rig.on(.interruptionEnded) == [], "no attempt while the call is on")
        rig.on(.callEnded)
        precondition(rig.last == [.stayAwake(true), .resume(rig.ladder!, step: 0)])
        // A call during the climb stops it.
        let id = rig.ladder!
        rig.on(.callBegan)
        precondition(rig.on(.resumed(id, step: 0, .failed)) == [] && rig.on(.resumeDue(id, step: 1)) == [])
        rig.on(.callEnded)
        rig.on(.resumed(rig.ladder!, step: 0, .ok))
        precondition(rig.state == .listening)
        // The input dies during a call without an interruption: leave it alone, come back after.
        rig.on(.callBegan)
        rig.on(.stalled(at: 5))
        precondition(rig.last == [.stayAwake(true), .halt, .retryLater(rig.retry!, after: 60)] && rig.state == .paused(.call))
        let before = rig.ladder
        rig.on(.callEnded)
        precondition(rig.ladder != before)
        // A restart that waits, or runs, when the call comes: no engine starts while he talks.
        for running in [true, false] {
            var busy = Rig.listening()
            busy.on(.stalled(at: 1))
            if !running { busy.on(.restarted(busy.restart!, ok: true)); busy.on(.stalled(at: 2)) }
            let old = busy.restart!
            busy.on(.callBegan)
            precondition(busy.last == [.feed(false), .stayAwake(true), .halt, .retryLater(busy.retry!, after: 60)] && busy.state == .paused(.call))
            precondition(busy.on(.restartDue(old)) == [] && busy.on(.restarted(old, ok: false)) == [], "running: \(running)")
            busy.on(.callEnded)
            precondition(busy.last == [.stayAwake(true), .resume(busy.ladder!, step: 0)])
        }
        // A call while the microphone is starting: the same, and what the start brings later still counts.
        var early = Rig.arming()
        let arm = early.arm!
        early.on(.callBegan)
        precondition(early.last == [.stayAwake(true), .halt, .retryLater(early.retry!, after: 60)] && early.state == .paused(.call))
        early.on(.armed(arm)); early.on(.detectorReady(arm)); early.on(.callEnded)
        early.on(.resumed(early.ladder!, step: 0, .ok))
        precondition(early.state == .listening)
        // Not armed during a call. Armed after it, if the app is still open.
        var off = Rig()
        off.on(.turnedOn); off.on(.callBegan)
        precondition(off.on(.appActive) == [.checkCall] && off.state == .off)
        off.on(.callEnded)
        precondition(off.check != nil)
    }

    // MARK: letting go (P3)

    static func disarmsForHimSignOutAndGateway() {
        for (event, why) in [(StandbyEvent.turnedOff, StandbyDisarm.user), (.signedOut, .signedOut), (.gatewayChanged, .gateway)] {
            for (name, start) in Rig.armed {
                var rig = start
                let stale: [StandbyEvent] = [.armed(rig.arm ?? 0), .detectorReady(rig.arm ?? 0), .resumed(rig.ladder ?? 0, step: 0, .ok),
                                             .restarted(rig.restart ?? 0, ok: true), .resumeDue(rig.ladder ?? 0, step: 1)]
                rig.on(event)
                precondition(rig.state == .off && rig.last.contains(.disarm(why)), "\(name) \(event)")
                for late in stale { precondition(rig.on(late) == [] && rig.state == .off, "\(name): a late \(late) wakes nothing") }
            }
            var off = Rig()
            precondition(off.on(event) == [], "nothing to let go of")
        }
        // After a gateway change the setting is still on: the next look arms for the new Mac.
        var rig = Rig.listening()
        let old = rig.check
        rig.on(.gatewayChanged); rig.on(.recheck)
        precondition(rig.check != old && rig.state == .off)
    }

    static func neverLetsGoWhileArmed() {
        let wake = WakeEvent(score: -0.1, phraseEnd: 48_000, variant: 0, look: 1, lookMs: 200)
        let events: [StandbyEvent] = [.appActive, .appNotActive, .recheck, .turnedOn, .routeChanged, .engineStopped(at: 1), .stalled(at: 1),
                                      .borrowerBegan, .borrowerEnded, .callBegan, .callEnded, .wake(wake), .conversationEnded,
                                      .interruptionBegan, .interruptionEnded, .mediaReset]
        for (name, start) in Rig.armed {
            for event in events {
                var rig = start
                rig.on(event)
                precondition(rig.state.isArmed, "\(name) \(event)")
                for effect in rig.last { if case .disarm = effect { preconditionFailure("P3: \(name) \(event) released the session") } }
            }
        }
    }
}

// MARK: restarts (P8), borrowers, wakes, conversations

extension StandbyStateTests {
    static func restartsBackOff() {
        var rig = Rig.listening()
        var now = 100.0
        for wait in [0, 1, 2, 4, 8, 16, 30, 30] as [Double] {
            rig.on(.engineStopped(at: now))
            let id = rig.restart!
            if wait > 0 {
                precondition(rig.last == [.stayAwake(true), .restartLater(id, after: wait)], "\(wait) s: \(rig.last)")
                precondition(rig.on(.stalled(at: now)) == [] && rig.on(.engineStopped(at: now)) == [], "one restart at a time")
                now += wait
                rig.on(.restartDue(id))
            }
            precondition(rig.last == [.restart(id)] && rig.state == .listening, "listening goes on across a restart")
            precondition(rig.on(.restarted(id, ok: true)) == [.stayAwake(false)])
            now += 5  // stops again soon after
        }
        now += 60  // it held: the next one is at once again
        rig.on(.stalled(at: now))
        precondition(rig.last == [.restart(rig.restart!)])
        // The new engine would not start: the session may be gone, so this is P4 now.
        rig.on(.restarted(rig.restart!, ok: false))
        precondition(rig.last == [.feed(false), .stayAwake(true), .resume(rig.ladder!, step: 0)] && rig.state == .paused(.interrupted))
        // An interruption outranks a waiting restart.
        var cut = Rig.listening()
        cut.on(.stalled(at: 1)); cut.on(.restarted(cut.restart!, ok: true)); cut.on(.stalled(at: 2))
        let waiting = cut.restart!
        cut.on(.interruptionBegan)
        precondition(cut.on(.restartDue(waiting)) == [])
    }

    static func borrowers() {
        var rig = Rig.listening()
        precondition(rig.on(.borrowerBegan) == [.feed(false)] && rig.state == .paused(.borrowerBusy))
        precondition(rig.on(.borrowerEnded) == [.feed(true)] && rig.state == .listening)
        // Voice mode or the recorder owns the session: do not arm under it. Arm when it ends.
        var off = Rig()
        off.on(.borrowerBegan); off.on(.turnedOn)
        precondition(off.on(.appActive) == [] && off.state == .off)
        off.on(.borrowerEnded)
        let check = off.check!
        off.on(.borrowerBegan)
        precondition(off.on(.ready(check)) == [] && off.state == .off, "voice mode started during the check")
    }

    static func wakeAndConversation() {
        let wake = WakeEvent(score: -0.1, phraseEnd: 48_000, variant: 0, look: 1, lookMs: 200)
        var rig = Rig.listening()
        precondition(rig.on(.wake(wake)) == [.feed(false), .converse(wake)] && rig.state == .conversation)
        precondition(rig.on(.wake(wake)) == [], "one conversation at a time")
        precondition(rig.on(.borrowerBegan) == [] && rig.state == .conversation, "its own voice session is the borrower")
        rig.on(.interruptionBegan)
        precondition(rig.state == .paused(.interrupted))
        rig.on(.interruptionEnded); rig.on(.resumed(rig.ladder!, step: 0, .ok))
        precondition(rig.state == .conversation, "a short interruption goes back to the conversation")
        precondition(rig.on(.conversationEnded) == [] && rig.state == .paused(.borrowerBusy))
        precondition(rig.on(.borrowerEnded) == [.feed(true)] && rig.state == .listening)
        for (name, start) in Rig.armed where start.state != .listening {
            var other = start
            precondition(other.on(.wake(wake)) == [], "\(name): a late wake is ignored")
        }
        // The microphone is gone for good: so is the conversation.
        rig.on(.appNotActive); rig.on(.wake(wake)); rig.on(.interruptionBegan); rig.on(.interruptionEnded)
        rig.on(.resumed(rig.ladder!, step: 0, .hopeless))
        rig.on(.appActive); rig.on(.ready(rig.check!)); rig.on(.armed(rig.arm!)); rig.on(.detectorReady(rig.arm!))
        precondition(rig.state == .listening)
    }

    /// He teaches it his voice: the takes read the live microphone and nothing listens for the phrase he keeps saying.
    static func teachingHasTheMicrophone() {
        let wake = WakeEvent(score: -0.1, phraseEnd: 48_000, variant: 0, look: 1, lookMs: 200)
        var rig = Rig.listening()
        let arm = rig.arm!
        precondition(rig.on(.teaching(true)) == [.feed(false)] && rig.state == .paused(.borrowerBusy))
        let meanwhile: [(StandbyEvent, String)] = [
            (.teaching(true), "said twice"), (.wake(wake), "a wake that was on its way"), (.recheck, "armed as it is"), (.borrowerBegan, "a recording"),
            (.borrowerEnded, "and its end"), (.notReady(arm, .bridge), "the next opening looks again"),
        ]
        for (event, what) in meanwhile { precondition(rig.on(event) == [] && rig.state == .paused(.borrowerBusy), what) }
        precondition(rig.on(.appActive) == [.refresh(arm)] && rig.state == .paused(.borrowerBusy))
        precondition(rig.on(.teaching(false)) == [.feed(true)] && rig.state == .listening && rig.on(.teaching(false)) == [])
        // The microphone keeps its rules: a call takes it, and it comes back to the lesson.
        rig.on(.teaching(true)); rig.on(.interruptionBegan)
        precondition(rig.state == .paused(.interrupted))
        rig.on(.interruptionEnded); rig.on(.resumed(rig.ladder!, step: 0, .ok))
        precondition(rig.state == .paused(.borrowerBusy))
        for (event, why) in [(StandbyEvent.turnedOff, StandbyDisarm.user), (.signedOut, .signedOut), (.gatewayChanged, .gateway)] {
            var closed = rig
            precondition(closed.on(event) == [.disarm(why)] && closed.on(.teaching(false)).allSatisfy { if case .check = $0 { return true } else { return false } })
        }
        // Off: the lesson arms the engine for itself, so Standby must not arm beside it. It looks again after.
        var off = Rig()
        off.on(.appActive); off.on(.turnedOn)
        let check = off.check!
        off.on(.teaching(true))
        precondition(off.on(.ready(check)) == [] && off.on(.turnedOn) == [] && off.on(.appActive) == [] && off.on(.recheck) == [] && off.state == .off)
        off.on(.teaching(false))
        precondition(off.last == [.check(off.check!)] && off.check != check)
        var never = Rig()
        never.on(.appActive)
        precondition(never.on(.teaching(true)) == [] && never.on(.teaching(false)) == [] && never.state == .off, "turned off stays off")
    }

    static func notReadyWhileArmed() {
        var rig = Rig.listening()
        let arm = rig.arm!
        rig.on(.borrowerBegan)
        precondition(rig.on(.notReady(arm, .bridge)) == [], "not under a borrower: the next opening looks again")
        rig.on(.borrowerEnded)
        rig.on(.notReady(arm, .bridge))
        precondition(rig.last == [.feed(false), .disarm(.notReady)] && rig.state == .off && rig.machine.need == .bridge)
        // He is not in the app to read the reason, so he is told.
        for open in [true, false] {
            var rig = Rig.listening()
            rig.on(.beat(StandbyPulse()))
            if !open { rig.on(.appNotActive) }
            rig.on(.notReady(rig.arm!, .aiConsent))
            precondition(rig.last == [.feed(false), .disarm(.notReady)] + (open ? [] : [.alarm(.ring)]) && rig.machine.need == .aiConsent, "\(rig.last)")
        }
        // Paused until he opens the app, and then something is missing: off, with the reason.
        var paused = Rig.needsForeground()
        paused.on(.appActive)
        precondition(paused.on(.notReady(paused.check!, .microphone)).contains(.disarm(.notReady)))
        precondition(paused.state == .off && paused.machine.need == .microphone)
    }

    static func mediaServicesReset() {
        var rig = Rig.listening()
        rig.on(.appNotActive); rig.on(.mediaReset)
        precondition(rig.last == [.feed(false), .stayAwake(true), .halt, .stayAwake(true), .resume(rig.ladder!, step: 0)])
        rig.on(.resumed(rig.ladder!, step: 0, .hopeless))  // the reset took the category with it, and P2 forbids setting it here
        precondition(rig.state == .paused(.needsForeground) && rig.last.contains(.notice(true)))
    }
}

// MARK: stopped without a word (section 6)

extension StandbyStateTests {
    static func alarmMovesWithTheHeartbeat() {
        // Every armed state: a heartbeat sets it two heartbeats ahead. The copy he got goes only once it listens again.
        for (name, start) in Rig.armed {
            var rig = start
            let gone = rig.state == .paused(.needsForeground)
            let expected: [StandbyEffect] = gone ? [] : (rig.state == .listening ? [.alarm(.clear)] : []) + [.alarm(.set(after: 240))]
            precondition(rig.on(.beat(StandbyPulse(every: 120))) == expected, "\(name): \(rig.last)")
        }
        var off = Rig()
        precondition(off.on(.beat(StandbyPulse())) == [], "a late heartbeat sets nothing")
        // He turns it off, signs out or goes to another Mac: he knows.
        for event in [StandbyEvent.turnedOff, .signedOut, .gatewayChanged] {
            var rig = Rig.listening()
            rig.on(.beat(StandbyPulse()))
            rig.on(event)
            precondition(rig.last.last == .alarm(.off), "\(event): \(rig.last)")
            precondition(rig.on(event) == [] && rig.on(.beat(StandbyPulse())) == [], "\(event) twice")
        }
    }

    static func alarmOnceAndNeverBoth() {
        // The ladder fails: he is told that it is paused, and not a second time by the alarm.
        var rig = Rig.listening()
        rig.on(.beat(StandbyPulse())); rig.on(.appNotActive)
        rig.on(.interruptionBegan); rig.on(.interruptionEnded)
        rig.on(.resumed(rig.ladder!, step: 5, .failed))
        precondition(rig.last == [.letGo, .stayAwake(false), .notice(true), .alarm(.off)], "\(rig.last)")
        // He opens the app and leaves before it has the microphone back. Nothing was said about that, so the alarm is set.
        rig.on(.appActive)
        precondition(rig.last == [.check(rig.check!), .alarm(.set(after: 1_200))], "\(rig.last)")
        rig.on(.appNotActive)
        precondition(rig.on(.ready(rig.check!)) == [] && rig.state == .paused(.needsForeground))
        // The same failure with the app open says nothing, so there the alarm stays.
        var open = Rig.listening()
        open.on(.beat(StandbyPulse(every: 60)))
        open.on(.interruptionBegan); open.on(.interruptionEnded); open.on(.resumed(open.ladder!, step: 0, .hopeless))
        precondition(open.last == [.letGo, .stayAwake(false), .check(open.check!), .alarm(.set(after: 120))], "\(open.last)")

        // iOS ended the app and he opens it: an alarm from before may still be set. Turned off before it listens, it goes.
        var again = Rig(machine: StandbyMachine(alarmed: true, beatEvery: 90))
        again.on(.turnedOn); again.on(.appActive)
        precondition(again.last == [.check(again.check!), .alarm(.set(after: 180))], "\(again.last)")
        precondition(again.on(.turnedOff) == [.alarm(.off)] && again.on(.turnedOff) == [])
        // Something is missing. He is told once more when that is his to settle, and only once when the Mac has it no more.
        for (need, repeats) in [(StandbyNeed.microphone, true), (.unreachable, true), (.bridge, false), (.signIn, false)] {
            var rig = Rig(machine: StandbyMachine(alarmed: true))
            rig.on(.turnedOn); rig.on(.appActive)
            precondition(rig.on(.notReady(rig.check!, need)) == [], "\(need): what is set stays")
            rig.on(.appActive)
            precondition(rig.last == [.check(rig.check!)] + (repeats ? [.alarm(.set(after: 1_200))] : []), "\(need): \(rig.last)")
            precondition(rig.on(.turnedOff) == [.alarm(.off)], "\(need)")
        }
    }
}

// MARK: a detector that dies in silence (sections 7 and 15)

extension StandbyStateTests {
    static func detectorThatFailsEveryLook() {
        let good = StandbyPulse(looks: 3), mixed = StandbyPulse(looks: 1, failures: 9), quiet = StandbyPulse(), bad = StandbyPulse(failures: 2)
        let set = StandbyEffect.alarm(.set(after: 1_200)), fine: [StandbyEffect] = [.alarm(.clear), set]
        var rig = Rig.listening()
        for pulse in [good, mixed, quiet] { precondition(rig.on(.beat(pulse)) == fine && rig.state == .listening, "\(pulse)") }
        // Every look failed: one new start, and "listening" is not said before the detector is ready again.
        precondition(rig.on(.beat(bad)) == [.feed(false), set, .prepare(rig.arm!)] && rig.state == .arming, "\(rig.last), \(rig.state)")
        precondition(rig.on(.detectorReady(rig.arm!)) == [.feed(true)] && rig.state == .listening)
        // A quiet room proves nothing, so the next failures still end it.
        precondition(rig.on(.beat(quiet)) == fine)
        var dead = rig
        dead.on(.appNotActive)
        precondition(dead.on(.beat(bad)) == [.feed(false), .disarm(.failed), .alarm(.ring)] && dead.state == .failed(.detector), "\(dead.last), \(dead.state)")
        precondition(dead.on(.beat(bad)) == [], "said once")
        // He opens the app: it starts from the beginning, and a detector that works again is given its second chance back.
        dead.on(.appActive); dead.on(.ready(dead.check!)); dead.on(.armed(dead.arm!)); dead.on(.detectorReady(dead.arm!))
        precondition(dead.on(.beat(bad)).last == .prepare(dead.arm!))
        // A look that worked in between wipes the slate.
        precondition(rig.on(.beat(mixed)) == fine && rig.on(.beat(bad)).last == .prepare(rig.arm!))
        // The new start fails: that is the end of it, at once, wherever he is.
        for open in [true, false] {
            var rig = rig
            if !open { rig.on(.appNotActive) }
            precondition(rig.on(.detectorFailed(rig.arm!)) == [.disarm(.failed), .alarm(.ring)] && rig.state == .failed(.detector), "\(rig.last)")
        }
        // Not once the first start failed with the app open: the screen says it. He has left: he is told.
        for open in [true, false] {
            var rig = Rig.arming()
            rig.on(.armed(rig.arm!)); rig.on(.beat(quiet))
            if !open { rig.on(.appNotActive) }
            precondition(rig.on(.detectorFailed(rig.arm!)) == [.disarm(.failed)] + (open ? [] : [.alarm(.ring)]), "\(rig.last)")
        }
        // While something else has the microphone nothing starts listening behind its back.
        var borrowed = Rig.listening()
        borrowed.on(.borrowerBegan)
        precondition(borrowed.on(.beat(bad)) == [set, .prepare(borrowed.arm!)] && borrowed.on(.detectorReady(borrowed.arm!)) == [])
        precondition(borrowed.on(.borrowerEnded) == [.feed(true)])
    }
}

// MARK: any order of events

extension StandbyStateTests {
    /// iOS sends these in any order. Whatever the order, the rules hold after every single event.
    static func randomWalkKeepsTheRules() {
        let wake = WakeEvent(score: -0.1, phraseEnd: 1, variant: 0, look: 1, lookMs: 1)
        var random = Seeded(state: 20_261_224)
        var visits: [String: Int] = [:]
        let ends: [StandbyEvent.Resume] = [.ok, .refused(held: true), .refused(held: true), .refused(held: false), .notStarted(of: 3), .notStarted(of: 6), .hopeless]
        for _ in 0..<300 {
            // Half of the time what comes next is an answer to something it asked for, as in the app.
            var rig = Rig(), noticed = false, now = 0.0, answers: [StandbyEvent] = []
            // The phone's side of the alarm. `counts`: it has listened, and nobody has turned it off since.
            var pending = false, shown = false, counts = false
            var deafSince = 0  // failing heartbeats since the last look that worked
            for _ in 0..<1_000 {
                now += Double(random.next(5))
                let id = rig.recent(random.next(4))
                let step = random.next(6)
                let often: [StandbyEvent] = [
                    .turnedOn, .appActive, .appNotActive, .recheck, .interruptionBegan, .interruptionEnded, .callBegan, .callEnded, .callEnded,
                    .borrowerBegan, .borrowerEnded, .borrowerEnded, .routeChanged, .stalled(at: now), .stalled(at: now), .engineStopped(at: now),
                    .wake(wake), .conversationEnded, .conversationEnded, .teaching(true), .teaching(false), .teaching(false),
                    .beat(StandbyPulse()), .beat(StandbyPulse(looks: 2)), .beat(StandbyPulse(looks: 1, failures: 1)), .beat(StandbyPulse(failures: 1)),
                ]
                // What ends everything, and answers nobody asked for or that come too late.
                let seldom: [StandbyEvent] = [
                    .turnedOff, .signedOut, .gatewayChanged, .mediaReset, .ready(id), .notReady(id, .bridge), .armed(id),
                    .armFailed(id, notActive: random.next(2) == 0), .detectorReady(id), .detectorFailed(id), .restartDue(id),
                    .restarted(id, ok: random.next(3) > 0), .retryDue(id), .retried(id, ends[random.next(ends.count)]), .resumeDue(id, step: step), .resumed(id, step: step, ends[random.next(ends.count)]),
                ]
                let events = random.next(8) == 0 ? seldom : often
                let event = answers.isEmpty || random.next(2) == 0 ? events[random.next(events.count)] : answers.remove(at: random.next(answers.count))
                let before = rig.machine
                let effects = rig.on(event), after = rig.machine
                visits["\(after.state)", default: 0] += 1
                for effect in effects {
                    visits[String("\(effect)".prefix { $0 != "(" }), default: 0] += 1
                    switch effect {
                    case .check(let id): answers.append(random.next(8) > 0 ? .ready(id) : .notReady(id, .aiConsent))
                    case .restartLater(let id, _): answers.append(.restartDue(id))
                    case .resumeLater(let id, let step, _): answers.append(.resumeDue(id, step: step))
                    case .arm(let id, _): answers += [random.next(8) > 0 ? .armed(id) : .armFailed(id, notActive: false), .detectorReady(id)]
                    case .resume(let id, let step): answers.append(.resumed(id, step: step, ends[random.next(ends.count)]))
                    case .restart(let id): answers.append(.restarted(id, ok: random.next(3) > 0))
                    case .retryLater(let id, _): answers.append(.retryDue(id))
                    case .retry(let id): answers.append(.retried(id, random.next(3) == 0 ? .ok : ends[random.next(ends.count)]))
                    case .checkCall: if random.next(2) == 0 { answers.append(.callEnded) }
                    case .prepare(let id): answers.append(random.next(8) > 0 ? .detectorReady(id) : .detectorFailed(id))
                    default: break
                    }
                    if answers.count > 6 { answers.removeFirst() }
                    switch effect {
                    case .arm:
                        precondition(after.appActive && after.enabled && !after.inCall && !after.borrowed && !after.teaching, "P1, P2: armed on \(event)")
                    case .resume, .restart, .retry:
                        precondition(!after.inCall && after.enabled, "an engine started during a call on \(event)")
                    case .retryLater(_, let wait):
                        precondition(wait == 60 && after.state == .paused(after.inCall ? .call : .interrupted))
                    case .checkCall: precondition(after.inCall)
                    case .disarm:
                        switch event {
                        case .turnedOff, .signedOut, .gatewayChanged, .notReady, .armFailed, .detectorFailed: break
                        case .beat(let pulse): precondition(pulse.looks == 0 && pulse.failures > 0 && after.state == .failed(.detector))
                        default: preconditionFailure("P3: \(event) released the session")
                        }
                        precondition(!after.state.isArmed)
                    case .restartLater(_, let wait): precondition(wait >= 1 && wait <= 30, "P8")
                    case .alarm(.set(let seconds)):
                        precondition(seconds == 1_200 && after.enabled, "set on \(event)")
                        pending = true
                    case .alarm(.ring): (pending, shown) = (false, true)
                    case .alarm(.clear): shown = false
                    case .alarm(.off): (pending, shown) = (false, false)
                    case .notice(true):
                        precondition(!noticed && (after.state == .paused(.needsForeground) || after.state == .paused(.interrupted)))
                        noticed = true
                    case .notice(false): noticed = false
                    case .feed(let on): precondition(on == (after.state == .listening) && (before.state == .listening) != on)
                    default: break
                    }
                }
                precondition(effects.contains(.feed(true)) || effects.contains(.feed(false)) || (before.state == .listening) == (after.state == .listening))
                if !after.enabled { precondition(after.state == .off, "off means off") }
                switch event {
                case .beat(let pulse) where before.state.isArmed && before.state != .paused(.needsForeground):
                    deafSince = pulse.looks > 0 ? 0 : pulse.failures > 0 ? deafSince + 1 : deafSince
                    precondition(deafSince < 2 || !after.state.isArmed, "listening over a dead detector: \(after.state)")
                default: if !after.state.isArmed { deafSince = 0 }
                }
                switch event {
                case .beat: counts = counts || after.state.isArmed && after.state != .paused(.needsForeground)
                case .turnedOff, .signedOut, .gatewayChanged:
                    precondition(!pending && !shown, "he turned it off: \(event)")
                    counts = false
                default: break
                }
                precondition(!(effects.contains(.notice(true)) && pending), "he is told once, not twice")
                if counts { precondition(pending || shown || noticed, "stopped without a word on \(event), \(after.state)") }
                if case .beat = event, after.state == .listening { precondition(pending && !shown) }
                if pending, random.next(50) == 0 { (pending, shown) = (false, true) }  // it is due
                if before.state.isArmed, !after.state.isArmed {
                    precondition(effects.contains { if case .disarm = $0 { return true } else { return false } }, "left armed on \(event) and kept the session")
                }
            }
        }
        // A walk that never gets anywhere proves nothing: every state and every effect, many times.
        let states: [StandbyState] = [.off, .arming, .listening, .conversation, .failed(.audio), .failed(.detector)] + StandbyState.Pause.allCases.map { .paused($0) }
        let effects = ["check", "arm", "refresh", "feed", "prepare", "halt", "resume", "resumeLater", "restart", "restartLater", "retry", "retryLater", "checkCall", "checkRoute", "converse",
                       "notice", "alarm", "stayAwake", "letGo", "disarm"]
        for name in states.map({ "\($0)" }) + effects { precondition(visits[name, default: 0] >= 200, "\(name) came up \(visits[name, default: 0]) times") }
    }

    // MARK: the way back (P4)

    /// What the machine makes of each end of a try. The calls themselves are in StandbyResumeTests.
    static func whatEachEndOfATryMeans() {
        func away() -> Rig {
            var rig = Rig.listening()
            rig.on(.beat(StandbyPulse())); rig.on(.appNotActive); rig.on(.interruptionBegan); rig.on(.interruptionEnded)
            return rig
        }
        let told: [StandbyEffect] = [.letGo, .stayAwake(false), .notice(true), .alarm(.off)]
        // Starts used up: he is told in the same moment, and nothing waits for the rest of the ladder.
        for limit in 1...6 {
            var rig = away()
            let id = rig.ladder!
            for step in 0..<limit {
                precondition(rig.state == .paused(.interrupted) && rig.machine.startsAgain(after: step, of: limit) == (step + 1 < limit))
                rig.on(.resumed(id, step: step, .notStarted(of: limit)))
                if step + 1 < limit { precondition(rig.last == [.resumeLater(id, step: step + 1, at: StandbyMachine.ladder[step])]); rig.on(.resumeDue(id, step: step + 1)) }
            }
            precondition(rig.last == told && rig.state == .paused(.needsForeground), "\(limit): \(rig.last)")
        }
        // A refused activation costs no start, and one that is still refused at the end of the ladder is final only when
        // nothing holds the microphone.
        for held in [true, false] {
            var rig = away()
            let id = rig.ladder!
            for step in 0...5 {
                if step > 0 { precondition(rig.on(.resumeDue(id, step: step)) == [.resume(id, step: step)]) }
                rig.on(.resumed(id, step: step, .refused(held: held)))
            }
            if held {
                precondition(rig.last == [.retryLater(rig.retry!, after: 60), .stayAwake(false), .notice(true), .alarm(.off)] && rig.state == .paused(.interrupted), "\(rig.last)")
                // iOS recommends to resume after all. The next failure is not told again.
                precondition(rig.on(.interruptionEnded) == [.stayAwake(true), .resume(rig.ladder!, step: 0)])
                rig.on(.resumed(rig.ladder!, step: 5, .refused(held: true)))
                precondition(rig.last == [.retryLater(rig.retry!, after: 60), .stayAwake(false), .alarm(.off)])
                rig.on(.retryDue(rig.retry!))
                precondition(rig.on(.retried(rig.retry!, .ok)) == [.stayAwake(false), .alarm(.set(after: 1_200)), .notice(false), .feed(true)] && rig.state == .listening)
            } else { precondition(rig.last == told && rig.state == .paused(.needsForeground), "\(rig.last)") }
        }
        // A new recommendation while the ladder waits: it starts over, once a climb.
        var hint = away()
        let first = hint.ladder!
        hint.on(.resumed(first, step: 0, .refused(held: true)))
        precondition(hint.on(.interruptionEnded) == [.stayAwake(true), .resume(hint.ladder!, step: 0)] && hint.ladder != first)
        precondition(hint.on(.resumeDue(first, step: 1)) == [], "the old ladder's time")
        hint.on(.resumed(hint.ladder!, step: 0, .refused(held: true)))
        precondition(hint.on(.interruptionEnded) == [], "P8: an answer to every refusal is no loop")
        // While a try runs it waits for that one, so no engine is started over another.
        var running = away()
        let one = running.ladder!
        precondition(running.on(.interruptionEnded) == [] && running.on(.appActive) == [])
        var worked = running
        precondition(worked.on(.resumed(one, step: 0, .ok)) == [.stayAwake(false), .feed(true)] && worked.state == .listening)
        precondition(running.on(.resumed(one, step: 0, .refused(held: false))) == [.stayAwake(true), .resume(running.ladder!, step: 0)] && running.ladder != one)
        // With the app open, and after an engine that failed by itself, starts are not counted.
        for open in [true, false] {
            var rig = open ? away() : Rig.listening()
            if open { rig.on(.resumed(rig.ladder!, step: 0, .refused(held: false))); rig.on(.appActive) }
            else { rig.on(.appNotActive); rig.on(.stalled(at: 1)); rig.on(.restarted(rig.restart!, ok: false)) }
            let id = rig.ladder!
            for step in 0..<5 {
                rig.on(.resumed(id, step: step, .notStarted(of: 1)))
                precondition(rig.last == [.resumeLater(id, step: step + 1, at: StandbyMachine.ladder[step])], "open \(open), step \(step): \(rig.last)")
                rig.on(.resumeDue(id, step: step + 1))
            }
            rig.on(.resumed(id, step: 5, .notStarted(of: 1)))
            precondition(rig.last.first == .letGo && rig.last.contains(.notice(true)) != open)
        }
        // Taken again in the middle: an interruption of its own, with its own time and its own starts.
        var twice = away()
        twice.on(.resumed(twice.ladder!, step: 0, .notStarted(of: 2)))
        twice.on(.interruptionBegan)
        precondition(twice.last == [.stayAwake(true), .retryLater(twice.retry!, after: 60)])
        twice.on(.interruptionEnded)
        precondition(twice.on(.resumed(twice.ladder!, step: 0, .notStarted(of: 2))) == [.resumeLater(twice.ladder!, step: 1, at: 0.3)])
        // A quiet try finds the session free: the interruption is over, and this was the climb's first try.
        var quiet = Rig.listening()
        quiet.on(.appNotActive); quiet.on(.interruptionBegan); quiet.on(.retryDue(quiet.retry!))
        quiet.on(.retried(quiet.retry!, .notStarted(of: 2)))
        guard case .resumeLater(let climb, step: 1, at: 0.3) = quiet.last.last else { preconditionFailure("\(quiet.last)") }
        quiet.on(.resumeDue(climb, step: 1))
        precondition(quiet.on(.resumed(climb, step: 1, .notStarted(of: 2))) == [.letGo, .stayAwake(false), .notice(true)])
    }

    struct Seeded {
        var state: UInt64
        mutating func next(_ limit: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(limit))
        }
    }

    /// The machine with the ids of what it asked for last, as the center keeps them.
    struct Rig {
        var machine = StandbyMachine()
        var last: [StandbyEffect] = []
        var check: Int?, arm: Int?, ladder: Int?, restart: Int?, retry: Int?
        private var ids = [0]
        var state: StandbyState { machine.state }
        func recent(_ back: Int) -> Int { ids[max(0, ids.count - 1 - back)] }

        @discardableResult mutating func on(_ event: StandbyEvent) -> [StandbyEffect] {
            (machine, last) = StandbyMachine.reduce(machine, event)
            for effect in last {
                switch effect {
                case .check(let id): check = id; ids.append(id)
                case .arm(let id, _): arm = id; ids.append(id)
                case .resume(let id, _): ladder = id; ids.append(id)
                case .restart(let id), .restartLater(let id, _): restart = id; ids.append(id)
                case .retryLater(let id, _): retry = id; ids.append(id)
                default: break
                }
            }
            return last
        }

        static func arming() -> Rig {
            var rig = Rig()
            rig.on(.turnedOn); rig.on(.appActive); rig.on(.ready(rig.check!))
            return rig
        }

        static func listening() -> Rig {
            var rig = arming()
            rig.on(.armed(rig.arm!)); rig.on(.detectorReady(rig.arm!))
            precondition(rig.state == .listening)
            return rig
        }

        static func needsForeground() -> Rig {
            var rig = listening()
            rig.on(.appNotActive); rig.on(.interruptionBegan); rig.on(.interruptionEnded)
            rig.on(.resumed(rig.ladder!, step: 5, .failed))
            return rig
        }

        /// Every armed state, by name.
        static var armed: [(String, Rig)] {
            var held = arming(), conversation = listening(), interrupted = listening(), climbing = listening()
            var call = listening(), borrower = listening(), restarting = listening()
            held.on(.armed(held.arm!))
            conversation.on(.wake(WakeEvent(score: 0, phraseEnd: 1, variant: 0, look: 1, lookMs: 1)))
            interrupted.on(.interruptionBegan)
            climbing.on(.interruptionBegan); climbing.on(.interruptionEnded)
            call.on(.callBegan)
            borrower.on(.borrowerBegan)
            restarting.on(.stalled(at: 1))
            return [("arming", arming()), ("microphone held", held), ("listening", listening()), ("conversation", conversation),
                    ("interrupted", interrupted), ("climbing", climbing), ("call", call), ("borrower", borrower),
                    ("restarting", restarting), ("needs foreground", needsForeground())]
        }
    }
}

extension StandbyEvent.Resume {
    /// iOS did not give the session back, and nothing else holds the microphone.
    static let failed = Self.refused(held: false)
}
