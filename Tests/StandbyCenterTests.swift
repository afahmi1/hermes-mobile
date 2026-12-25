import Foundation

/// The center with a fake microphone, a scripted detector and a hand-driven clock (docs/voice/STANDBY.md, sections 6 to 8,
/// 10 and 14). Samples carry their own number, so a gap or a repeat shows.
@main @MainActor
struct StandbyCenterTests {
    static func main() async {
        await offDoesNothing()
        await armsWhenReady()
        await saysWhatIsMissing()
        await armsWhenTheAppOpens()
        await signOutAndGateway()
        await wakeConversationAndBack()
        await aConversationThatCannotStart()
        await aChatThatIsNeverReady()
        await anOldConversationEndsLate()
        await audioAcrossTheBoundary()
        await interruptionLadder()
        await interruptionWithoutAnEnd()
        await whatIOSSaid()
        await rowsForEachBridge()
        await timeToAct()
        await aCallWithoutAnEnd()
        await restartsBackOff()
        await heartbeatByAudio()
        await tuningFromTheMac()
        await borrowersAndCalls()
        await anotherPhrase()
        await detectorFailure()
        await stoppedWithoutAWord()
        await aDetectorThatDies()
        await teachingWhileItListens()
        await teachingWhileOff()
        await takesThatTeachNothing()
        await aLessonHeLeaves()
        await aLessonThatCannotStart()
        await teachAgainAndForget()
        print("StandbyCenter: ok (30 scenarios: arming, needs, sign-out, wake to conversation, not ready, audio, ladder, quiet tries, heartbeat, alarm, dying detector, tuning, teaching)")
    }

    static func offDoesNothing() async {
        let rig = Rig(enabled: false)
        rig.center.appPhase(.active)
        rig.center.recheck()
        rig.center.appPhase(.inactive); rig.center.appPhase(.background); rig.center.appPhase(.active)
        rig.center.borrowersChanged(true); rig.center.borrowersChanged(false)
        rig.center.gatewayWillChange(signingOut: true)
        await rig.settle()
        precondition(rig.reads == 0 && rig.tuningReads == 0 && rig.audio.log.isEmpty && rig.detectors == 0 && rig.states.isEmpty)
        precondition(rig.bodies.isEmpty && rig.notices.isEmpty && rig.awake.isEmpty && rig.stops == 0 && !rig.audio.watched, "off: no request, no session call")
        for await _ in rig.center.audio(from: 0) { preconditionFailure("no audio while off") }
    }

    static func armsWhenReady() async {
        let rig = Rig(enabled: false)
        rig.center.appPhase(.active)
        rig.center.setEnabled(true)
        await rig.wait { rig.center.state == .listening }
        precondition(rig.states == [.arming, .listening] && rig.defaults.bool(forKey: "hm.standby.enabled"))
        precondition(rig.audio.log == ["arm par_mix"] && rig.center.need == nil && rig.center.reason == nil)
        await rig.wait { rig.rows.contains { $0["e"] as? String == "arm" } }
        let row = rig.rows.first { $0["e"] as? String == "arm" }!
        precondition(row["why"] as? String == "user" && row["recipe"] as? String == "par_mix" && row["out"] as? String == "speaker")
        precondition(row["in"] as? String == "mic_builtin" && row["rate"] as? Int == 48_000)
        // Opening the app again re-arms nothing: arming is the one moment his music clicks.
        rig.center.appPhase(.background); rig.center.appPhase(.active)
        await rig.settle()
        precondition(rig.audio.log == ["arm par_mix"] && rig.states == [.arming, .listening])
        rig.center.setEnabled(false)
        await rig.settle()
        precondition(rig.center.state == .off && rig.audio.log == ["arm par_mix", "disarm"] && !rig.defaults.bool(forKey: "hm.standby.enabled"))
        precondition(rig.stops == 1 && rig.audio.log.last == "disarm", "voice mode stops before the session goes")
        precondition(rig.rows.last?["e"] as? String == "disarm" && rig.rows.last?["why"] as? String == "user")
    }

    static func saysWhatIsMissing() async {
        // Everything missing at once: he is told one thing at a time, in the order he can settle them.
        let bare = Rig()
        bare.lacking = Set(StandbyNeed.allCases)
        bare.center.appPhase(.active)
        for need in [StandbyNeed.signIn, .phrase, .microphone, .voiceModels, .wakeModels, .unreachable, .aiConsent, .bridge] {
            await bare.wait { bare.center.need == need }
            bare.lacking.remove(need)
            bare.center.recheck()
        }
        await bare.wait { bare.center.state == .listening }
        for need in StandbyNeed.allCases {
            let rig = Rig()
            rig.lacking = [need]
            rig.center.appPhase(.active)
            await rig.wait { rig.center.need != nil }
            precondition(rig.center.need == need && rig.center.reason == need.text && rig.center.state == .off)
            precondition(rig.audio.log.isEmpty && rig.detectors == 0, "\(need): nothing is touched")
            rig.lacking = []
            rig.center.recheck()
            await rig.wait { rig.center.state == .listening }
            precondition(rig.center.need == nil && rig.center.reason == nil)
            // Taken back while armed: the next opening lets go and says so. A Mac that does not answer changes nothing.
            rig.lacking = [.unreachable]
            rig.center.appPhase(.background); rig.center.appPhase(.active)
            await rig.settle()
            precondition(rig.center.state == .listening)
            if need == .unreachable { continue }
            rig.lacking = [need]
            rig.center.appPhase(.background); rig.center.appPhase(.active)
            await rig.wait { rig.center.state == .off }
            precondition(rig.center.need == need && rig.audio.log.last == "disarm")
        }
    }

    static func armsWhenTheAppOpens() async {
        // Turned on with the app away: nothing until he opens it (P1).
        let rig = Rig(enabled: false)
        rig.center.appPhase(.background)
        rig.center.setEnabled(true)
        await rig.settle()
        precondition(rig.reads == 0 && rig.audio.log.isEmpty)
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        // The engine refused because the app had just left: off without a failure, and the next opening arms.
        let raced = Rig()
        raced.audio.armFault = .notActive
        raced.center.appPhase(.active)
        await raced.wait { raced.audio.log == ["arm par_mix", "disarm"] }
        precondition(raced.center.state == .off && raced.center.reason == nil)
        raced.audio.armFault = nil
        raced.center.appPhase(.background); raced.center.appPhase(.active)
        await raced.wait { raced.center.state == .listening }
        // A real failure says so, and the next opening tries again.
        let broken = Rig()
        broken.audio.armFault = StandbyFault(code: 561_017_449)
        broken.center.appPhase(.active)
        await broken.wait { broken.center.state == .failed(.audio) }
        precondition(broken.center.reason != nil)
        await broken.settle()
        precondition(broken.rows.map { $0["e"] as? String } == ["error"] && broken.rows[0]["fourcc"] as? String == "!pri" && broken.rows[0]["at"] as? String == "arm")
        broken.audio.armFault = nil
        broken.center.appPhase(.inactive); broken.center.appPhase(.active)
        await broken.wait { broken.center.state == .listening }
        // He turned it off while the microphone was starting: what comes back late starts nothing.
        let late = Rig()
        late.audio.slow = true
        late.center.appPhase(.active)
        await late.wait { late.audio.waiting != nil }
        late.center.setEnabled(false)
        late.audio.waiting?.resume()
        await late.settle()
        precondition(late.center.state == .off && late.audio.log == ["arm par_mix", "disarm"] && late.detectors == 1)
        precondition(late.rows.isEmpty, "it never armed, so there is nothing to report")
    }

    static func signOutAndGateway() async {
        for signingOut in [true, false] {
            let rig = Rig()
            rig.tuning = #"{"v":1,"tuning":{"threshold":-0.7}}"#
            rig.center.appPhase(.active)
            await rig.wait { rig.center.state == .listening && rig.defaults.data(forKey: "hm.standby.tuning") != nil }
            let stream = rig.center.audio(from: 0)
            rig.audio.hear(1_600)
            rig.center.gatewayWillChange(signingOut: signingOut)
            precondition(rig.center.state == .off && rig.audio.log.last == "disarm")
            var heard = 0
            for await piece in stream { heard += piece.count }
            precondition(heard == 1_600, "the stream ends with Standby")
            precondition(rig.defaults.data(forKey: "hm.standby.tuning") == nil, "the old Mac's tuning goes with it")
            // The new Mac does not list Standby: the old one's yes does not count here.
            rig.features = ["voice_v1"]
            rig.center.recheck()
            await rig.wait { rig.center.need == .bridge }
            precondition(rig.center.state == .off && rig.audio.log.filter { $0.hasPrefix("arm") }.count == 1)
        }
        // The answer of the Mac he just left arrives late and is not taken for the new one's.
        let rig = Rig()
        rig.holdReads = true
        rig.center.appPhase(.active)
        await rig.wait { rig.heldRead != nil }
        rig.center.gatewayWillChange(signingOut: false)
        rig.holdReads = false
        rig.features = []
        rig.center.recheck()
        rig.heldRead?.resume(returning: BridgeCapabilities(features: Rig.all, deviceID: "old", manageDevices: false))
        await rig.settle()
        precondition(rig.center.state == .off && rig.center.need == .bridge && rig.audio.log.isEmpty)
    }
}

// MARK: wakes, audio, getting the microphone back

extension StandbyCenterTests {
    static func numbers(_ range: Range<Int64>) -> [Float] { range.map(Float.init) }

    static func wakeConversationAndBack() async {
        let rig = Rig(wakeAt: 48_000)
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        await rig.hear(until: { rig.wakes.count == 1 })
        precondition(rig.states == [.arming, .listening, .conversation] && rig.wakes[0].phraseEnd == 48_000)
        await rig.settle()
        precondition(!rig.rows.contains { $0["e"] as? String == "wake" }, "the row waits until it is known whether a message went out")
        rig.center.conversationEnded(StandbyConversationEnd(why: .silence, turns: 2, seconds: 31))
        rig.center.conversationEnded(StandbyConversationEnd(why: .error))  // said twice
        precondition(rig.states.last == .listening && rig.center.state == .listening)
        await rig.settle()
        let rows = rig.rows.filter { ["wake", "conv"].contains($0["e"] as? String) }
        precondition(rows.count == 2 && rows[0]["sent"] as? Bool == true && rows[1]["why"] as? String == "silence" && rows[1]["turns"] as? Int == 2)
        // Listening again starts at the present, and the next wake is still numbered from the start of the arming.
        let again = rig.audio.heard
        await rig.hear(until: { rig.wakes.count == 2 })
        precondition(rig.wakes[1].phraseEnd == again + 48_000, "\(rig.wakes[1]) after \(again)")
        precondition(rig.audio.log == ["arm par_mix"], "one arming, one input, all the way")
        // Turned off in the middle of the conversation: it ends as off, whatever the conversation says later.
        rig.center.setEnabled(false)
        rig.center.conversationEnded(StandbyConversationEnd(why: .user, turns: 1, seconds: 4))
        await rig.settle()
        precondition(rig.center.state == .off && rig.rows.filter { $0["e"] as? String == "conv" }.count == 2)
    }

    /// Section 15: his chat is not ready, so the log says that, not only that something went wrong.
    static func aConversationThatCannotStart() async {
        let rig = Rig(wakeAt: 16_000)
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        for (result, faults) in [(StandbyConversationResult.notReady, ["nrdy conversation"]),
                                 (StandbyConversationResult(why: .error, sent: true, turns: 1, seconds: 12.6), [])] {
            let before = rig.rows.count, wakes = rig.wakes.count
            await rig.hear(until: { rig.wakes.count == wakes + 1 })
            rig.center.conversationEnded(StandbyConversationEnd(result))
            precondition(rig.center.state == .listening)
            await rig.settle()
            let rows = rig.rows.suffix(from: before).filter { $0["e"] as? String != "beat" }
            precondition(rows.map { $0["e"] as! String } == ["wake", "conv"] + faults.map { _ in "error" }, "\(rows)")
            precondition(rows[rows.startIndex]["sent"] as? Bool == result.sent)
            let conv = rows[rows.startIndex + 1]
            precondition(conv["why"] as? String == "error" && conv["turns"] as? Int == result.turns && conv["secs"] as? Int == Int(result.seconds.rounded()))
            precondition(rows.dropFirst(2).map { "\($0["fourcc"] ?? "") \($0["at"] ?? "")" } == faults)
        }
        // A reply the Mac could not say. It has a word of its own, and a bridge that does not know it reads "error".
        for (feature, why) in [([], "error"), (["standby_diagnostics_v2"], "no_audio")] as [([String], String)] {
            let mute = Rig(wakeAt: 16_000)
            mute.features += feature
            mute.center.appPhase(.active)
            await mute.wait { mute.center.state == .listening }
            await mute.hear(until: { mute.wakes.count == 1 })
            mute.center.conversationEnded(StandbyConversationEnd(StandbyConversationResult(why: .noAudio, sent: true, turns: 1, seconds: 4)))
            await mute.settle()
            precondition(mute.center.state == .listening && mute.rows.last?["e"] as? String == "conv" && mute.rows.last?["why"] as? String == why, "\(mute.rows.suffix(2))")
        }
    }

    /// Every wake would end like this one, and he would hear nothing of it. What is his to settle ends Standby and tells him.
    static func aChatThatIsNeverReady() async {
        for (missing, open, off) in [(StandbyNeed.aiConsent, false, true), (.signIn, false, true), (.aiConsent, true, true), (.unreachable, false, false), (.bridge, false, false)] {
            let rig = Rig(wakeAt: 16_000)
            rig.center.appPhase(.active)
            await rig.wait { rig.center.state == .listening }
            if !open { rig.center.appPhase(.background) }
            await rig.hear(until: { rig.wakes.count == 1 })
            rig.lacking = [missing]
            rig.center.conversationEnded(StandbyConversationEnd(why: .error, turns: 1, seconds: 3))
            await rig.settle()
            precondition(rig.center.state == .listening, "\(missing): it started, so nothing was missing")
            await rig.hear(until: { rig.wakes.count == 2 })
            rig.center.conversationEnded(StandbyConversationEnd(.notReady))
            await rig.settle()
            precondition(rig.center.state == (off ? .off : .listening) && rig.center.need == (off ? missing : nil), "\(missing): \(rig.center.state)")
            precondition(rig.alarms.contains(.ring) == (off && !open), "\(missing), open \(open): \(rig.alarms)")
            precondition((rig.audio.log.last == "disarm") == off, "a Mac that is away or restarting costs him nothing: the microphone could not come back")
        }
    }

    /// The Mac took its time, he lost the microphone and came back, and the next conversation runs. Only its own end ends it.
    static func anOldConversationEndsLate() async {
        let rig = Rig(wakeAt: 16_000)
        rig.holdsConversations = true
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        await rig.hear(until: { rig.heldConversations.count == 1 })
        rig.audio.resumeFault = .categoryLost
        rig.audio.onEvent?(.interruptionBegan); rig.audio.onEvent?(.interruptionEnded)
        await rig.wait { rig.center.state == .listening }
        await rig.hear(until: { rig.heldConversations.count == 2 })
        rig.heldConversations[0].resume(returning: StandbyConversationEnd(.notReady))
        await rig.settle()
        precondition(rig.center.state == .conversation, "\(rig.center.state)")
        rig.heldConversations[1].resume(returning: StandbyConversationEnd(why: .goodbye, turns: 2, seconds: 9))
        await rig.wait { rig.center.state == .listening }
        await rig.settle()
        precondition(rig.rows.filter { $0["e"] as? String == "conv" }.map { $0["why"] as? String } == ["error", "goodbye"])
        precondition(rig.rows.filter { $0["e"] as? String == "wake" }.count == 2, "each wake is in the log once")

        // He went to another Mac meanwhile. What happened with the old one is not for the new one's log.
        let moved = Rig(wakeAt: 16_000)
        moved.holdsConversations = true
        moved.center.appPhase(.active)
        await moved.wait { moved.center.state == .listening }
        await moved.hear(until: { moved.heldConversations.count == 1 })
        moved.center.gatewayWillChange(signingOut: false)
        moved.center.recheck()
        await moved.wait { moved.center.state == .listening }
        await moved.settle()
        moved.heldConversations[0].resume(returning: StandbyConversationEnd(why: .interrupted, turns: 1, seconds: 4))
        await moved.settle()
        precondition(moved.center.state == .listening)
        let told = moved.rows.compactMap { $0["e"] as? String }.filter { $0 == "wake" || $0 == "conv" }
        precondition(told.isEmpty, "\(told)")
    }

    static func audioAcrossTheBoundary() async {
        let rig = Rig(wakeAt: 47_300)
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        await rig.hear(until: { rig.wakes.count == 1 })
        // 200 ms before the phrase end: part of it is past, the rest has not been said yet.
        let stream = rig.center.audio(after: rig.wakes[0])
        precondition(rig.audio.heard > 47_300 && rig.audio.heard < 76_800)
        for size in [1_600, 1, 799, 4_096, 1_600, 12_345, 20_000] { rig.audio.hear(size) }
        let last = rig.audio.heard
        rig.center.setEnabled(false)
        var heard: [Float] = []
        for await piece in stream { heard += piece }
        precondition(heard == numbers(44_100..<last), "exact across the ring, the live audio and every piece size")
    }

    static func interruptionLadder() async {
        let rig = Rig()
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        rig.center.appPhase(.background)
        // Back in place at once.
        rig.audio.onEvent?(.interruptionBegan); rig.audio.onEvent?(.interruption(StandbyNotice(kind: .inactive, source: .system)))
        precondition(rig.center.state == .paused(.interrupted) && rig.audio.log.last == "halt" && rig.awake.last == true)
        rig.audio.onEvent?(.interruptionEnded); rig.audio.onEvent?(.interruption(StandbyNotice(kind: .recommendation, advice: .resume)))
        await rig.wait { rig.center.state == .listening }
        precondition(rig.audio.log == ["arm par_mix", "halt", "resume"] && rig.awake.last == false)
        // Every try fails: 0, 0.3, 1, 3, 10 and 30 s after the end, then one notice.
        rig.audio.log = []
        rig.audio.resumeFault = StandbyFault(code: 560_557_684)
        rig.audio.onEvent?(.interruptionBegan)
        await rig.pass(seconds: 2)
        let end = rig.clock.nowMs
        rig.audio.onEvent?(.interruptionEnded)
        let stream = rig.center.audio(from: 0)
        await rig.pass(seconds: 60)
        precondition(rig.audio.resumedAt.suffix(6).map { $0 - end } == [0, 300, 1_000, 3_000, 10_000, 30_000], "\(rig.audio.resumedAt)")
        precondition(rig.center.state == .paused(.needsForeground) && rig.notices == [true] && rig.awake.last == false)
        for await _ in stream {}
        precondition(!rig.audio.log.contains("disarm") && !rig.audio.log.contains("arm par_mix"), "P1, P3: neither released nor armed from here")
        let tries = rig.rows.filter { $0["e"] as? String == "resume" }
        precondition(tries.map { $0["step"] as! Int } == [0, 0, 1, 2, 3, 4, 5] && tries[0]["ok"] as? Bool == true && tries[6]["code"] as? Int == 560_557_684)
        precondition(rig.rows.filter { $0["e"] as? String == "pause" }.map { $0["why"] as! String } == ["interrupted", "interrupted", "needs_foreground"])
        // He opens the app.
        rig.audio.resumeFault = nil
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        precondition(rig.audio.log.last == "arm par_mix" && rig.notices == [true, false])
    }

    /// iOS never says that the interruption is over: a try every 60 s that nobody hears of until one works.
    static func interruptionWithoutAnEnd() async {
        let rig = Rig()
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        rig.center.appPhase(.background)
        rig.audio.resumeFault = StandbyFault(code: 560_557_684)
        let began = rig.clock.nowMs
        rig.audio.onEvent?(.interruptionBegan)
        await rig.settle()
        let rows = rig.rows.count, alarms = rig.alarms
        await rig.pass(seconds: 185)
        precondition(rig.audio.resumedAt.map { $0 - began } == [60_000, 120_000, 180_000], "\(rig.audio.resumedAt)")
        precondition(rig.rows.count == rows && rig.notices.isEmpty && rig.alarms == alarms && rig.center.state == .paused(.interrupted), "\(rig.rows.suffix(2))")
        // He takes a call: not one try while he talks, however long. After it the ladder runs, and that one is heard of.
        rig.audio.onEvent?(.callBegan)
        await rig.pass(seconds: 200)
        precondition(rig.audio.resumedAt.count == 3)
        rig.audio.onEvent?(.callEnded)
        await rig.settle()
        precondition(rig.audio.resumedAt.count == 4 && rig.rows.count > rows && rig.rows.last?["e"] as? String == "resume", "\(rig.rows.suffix(2))")
        // Taken again in the middle of that: back to the quiet tries, and one works.
        rig.audio.onEvent?(.interruptionBegan)
        await rig.pass(seconds: 61)
        precondition(rig.audio.resumedAt.count == 5 && rig.center.state == .paused(.interrupted))
        let before = rig.rows.count
        rig.audio.resumeFault = nil
        await rig.pass(seconds: 60)
        precondition(rig.center.state == .listening && rig.audio.resumedAt.count == 6 && rig.awake.last == false)
        let told = rig.rows.suffix(from: before)
        precondition(told.count == 1 && told.last?["e"] as? String == "resume" && told.last?["ok"] as? Bool == true, "\(told)")
        precondition(!rig.audio.log.dropFirst().contains { $0.hasPrefix("arm") || $0 == "disarm" } && rig.notices.isEmpty, "P1 to P3: \(rig.audio.log)")
        precondition(rig.alarms.suffix(2) == [.clear, .set(after: 1_200)], "and what he was told meanwhile is taken back")
        await rig.pass(seconds: 120)
        precondition(rig.audio.resumedAt.count == 6, "no more tries once it listens")
    }

    /// Version 2 of the rows: one for each thing iOS says, in both its ways, with what was so at that moment (docs/voice/bridge.md).
    static func whatIOSSaid() async {
        func said(_ rig: Rig) -> [[String: Any]] { rig.rows.filter { $0["e"] as? String == "intr" } }
        func same(_ row: [String: Any], _ wanted: [String: Any]) -> Bool { NSDictionary(dictionary: row).isEqual(to: wanted.merging(["e": "intr"]) { $1 }) }
        let rig = Rig()
        rig.features += ["standby_diagnostics_v2"]
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        rig.center.appPhase(.background)
        rig.audio.resumeFault = StandbyFault(code: 561_017_449, domain: .osstatus)
        let began = Int(rig.date.timeIntervalSince1970)
        rig.situation = StandbySituation(app: .background, otherAudio: true, secondsLeft: 27.9)
        // The new way first, as either can be. The twin completes the row, and it counts as one event.
        rig.audio.onEvent?(.interruption(StandbyNotice(kind: .inactive, reason: .standard, source: .system)))
        rig.audio.onEvent?(.interruption(StandbyNotice(kind: .began, reason: .suspended, wasSuspended: true)))
        await rig.settle()
        let around: [String: Any] = ["app": "background", "other": true, "left": 27, "n": 1]
        precondition(said(rig).count == 1 && same(said(rig)[0], around.merging(["t": began, "since": 0, "new": "inactive", "src": "system", "why": "default",
                                                                              "old": "began", "reason": "app_was_suspended", "suspended": true]) { $1 }), "\(said(rig))")
        // Over after 127 s, and refused: each call has a row of its own, with the tuning it ran under.
        rig.date += 127
        rig.audio.onEvent?(.interruption(StandbyNotice(kind: .ended, shouldResume: false)))
        rig.audio.onEvent?(.interruption(StandbyNotice(kind: .recommendation, advice: .wait)))
        await rig.settle()
        precondition(said(rig).count == 2 && same(said(rig)[1], around.merging(["t": began + 127, "since": 127, "old": "ended", "resume": false,
                                                                              "new": "recommendation", "rec": "should_not_resume"]) { $1 }), "\(said(rig))")
        let tries = rig.rows.filter { $0["e"] as? String == "try" }
        precondition(tries.count == 1 && NSDictionary(dictionary: tries[0]).isEqual(to: around.merging([
            "e": "try", "t": began + 127, "since": 127, "step": 0, "call": "activate", "ok": false, "code": 561_017_449, "domain": "osstatus", "ms": 0,
            "order": "activate_first", "starts": 3, "deact": "never"]) { $1 }), "\(tries)")
        precondition(rig.audio.resumedAt.count == 1, "the twin asks for no second try")
        // Taken again before it was back, in the old way only: a number of its own, and the row comes when no twin did.
        rig.date += 3
        rig.audio.onEvent?(.interruptionBegan)
        await rig.settle()
        precondition(said(rig).count == 2)
        await rig.pass(seconds: 1.1)
        precondition(said(rig).count == 3 && said(rig)[2]["n"] as? Int == 2 && said(rig)[2]["since"] as? Int == 0 && said(rig)[2]["new"] == nil, "\(said(rig))")
        rig.audio.resumeFault = nil
        rig.audio.onEvent?(.interruptionEnded)
        await rig.wait { rig.center.state == .listening }
        await rig.pass(seconds: 2)
        let numbers = rig.rows.filter { ["pause", "resume"].contains($0["e"] as? String) }.map { "\($0["e"]!) \($0["n"] ?? "none")" }
        precondition(numbers == ["pause 1", "resume 1", "resume 2"], "\(numbers)")
        precondition(rig.rows.filter { $0["e"] as? String == "try" }.suffix(2).map { "\($0["call"]!) \($0["ok"]!) \($0["n"]!)" } == ["activate true 2", "start true 2"])
        // The app gave the session back itself: written down, and nothing else happens. A recommendation while it listens too.
        let states = rig.states.count
        rig.audio.onEvent?(.interruption(StandbyNotice(kind: .inactive, source: .app)))
        rig.audio.onEvent?(.interruption(StandbyNotice(kind: .recommendation, advice: .resume)))
        await rig.pass(seconds: 2)
        precondition(rig.states.count == states && said(rig).suffix(2).map { "\($0["new"]!) \($0["n"] ?? "none")" } == ["inactive none", "recommendation none"], "\(said(rig).suffix(2))")
        // A call has the number of what it leads to. One he declined has its own.
        rig.audio.onEvent?(.callBegan); rig.audio.onEvent?(.callEnded)
        rig.audio.onEvent?(.callBegan); rig.audio.onEvent?(.interruptionBegan)
        await rig.pass(seconds: 2)
        precondition(rig.rows.filter { $0["why"] as? String == "call" }.map { $0["n"] as? Int } == [3, 4] && said(rig).last?["n"] as? Int == 4)
        // With Standby off nothing is written.
        rig.center.setEnabled(false)
        await rig.settle()
        let rows = rig.rows.count
        rig.audio.onEvent?(.interruption(StandbyNotice(kind: .inactive, source: .app)))
        rig.audio.onEvent?(.interruptionBegan)
        await rig.pass(seconds: 2)
        precondition(rig.rows.count == rows && rig.center.state == .off)
    }

    /// One unknown row and a bridge refuses all of a report. So each gets the version it lists, also when that changes.
    static func rowsForEachBridge() async {
        for v2 in [false, true] {
            let rig = Rig()
            if v2 { rig.features += ["standby_diagnostics_v2"] }
            rig.center.appPhase(.active)
            await rig.wait { rig.center.state == .listening }
            rig.center.appPhase(.background)
            rig.audio.resumeFault = StandbyFault(code: 2_003_329_396)
            rig.audio.onEvent?(.interruptionBegan); rig.audio.onEvent?(.interruptionEnded)
            await rig.pass(seconds: 40)
            let events = Set(rig.rows.map { $0["e"] as! String })
            precondition(events == (v2 ? ["arm", "pause", "error", "resume", "intr", "try"] : ["arm", "pause", "error", "resume"]), "\(events)")
            precondition(rig.bodies.allSatisfy { $0["v"] as? Int == (v2 ? 2 : 1) } && rig.situations == (v2 ? 8 : 0), "\(rig.situations)")
            precondition(v2 || !rig.rows.contains { $0["n"] != nil })
        }
        // The bridge went back a version while Standby was on. The next opening finds out, and nothing of version 2 goes there.
        let rig = Rig()
        rig.features += ["standby_diagnostics_v2"]
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        rig.features = Rig.all
        rig.center.appPhase(.background); rig.center.appPhase(.active)
        await rig.settle()
        let before = rig.bodies.count
        rig.audio.onEvent?(.interruptionBegan); rig.audio.onEvent?(.interruptionEnded)
        await rig.pass(seconds: 2)
        precondition(rig.bodies.count > before && rig.bodies.suffix(from: before).allSatisfy { $0["v"] as? Int == 1 })
        precondition(rig.rows.suffix(2).map { $0["e"] as! String } == ["pause", "resume"], "\(rig.rows.suffix(2))")
    }

    /// The time iOS gives an app without audio: held from the first moment until the climb is over, and always given back once.
    static func timeToAct() async {
        func away() async -> Rig {
            let rig = Rig()
            rig.center.appPhase(.active)
            await rig.wait { rig.center.state == .listening }
            rig.center.appPhase(.background)
            return rig
        }
        // A short one: a single task, from the moment the microphone is taken until it is back.
        let short = await away()
        short.audio.onHalt = { [unowned short] in precondition(short.time.held == [1], "asked for before the input stops") }
        short.audio.onEvent?(.interruptionBegan)
        precondition(short.time.held == [1] && short.time.log == ["begin 1"], "\(short.time.log)")
        await short.pass(seconds: 20)
        precondition(short.time.held == [1])
        short.audio.onEvent?(.interruptionEnded)
        await short.wait { short.center.state == .listening }
        precondition(short.time.held.isEmpty && short.time.log == ["begin 1", "end 1"], "\(short.time.log)")
        // No try works: held through all of the ladder, and given back when he is told.
        let ladder = await away()
        ladder.audio.resumeFault = StandbyFault(code: 560_557_684)
        ladder.audio.onEvent?(.interruptionBegan); ladder.audio.onEvent?(.interruptionEnded)
        await ladder.pass(seconds: 29)
        precondition(ladder.time.held == [1] && ladder.notices.isEmpty)
        await ladder.pass(seconds: 2)
        precondition(ladder.time.log == ["begin 1", "end 1"] && ladder.notices == [true], "\(ladder.time.log)")
        // A long one: iOS takes the time back in the middle of the wait. What comes after it gets new time.
        let long = await away()
        long.audio.onEvent?(.interruptionBegan)
        await long.pass(seconds: 28)
        long.time.expire()
        precondition(long.time.held.isEmpty && long.time.log == ["begin 1", "end 1"], "an app that keeps it is ended by iOS: \(long.time.log)")
        await long.pass(seconds: 20)
        long.audio.onEvent?(.interruptionEnded)
        await long.wait { long.center.state == .listening }
        precondition(long.time.log == ["begin 1", "end 1", "begin 2", "end 2"], "\(long.time.log)")
        // It runs out during the climb, and he loses the microphone again: the new interruption asks for time of its own.
        let twice = await away()
        twice.audio.resumeFault = StandbyFault(code: 561_017_449)
        twice.audio.onEvent?(.interruptionBegan); twice.audio.onEvent?(.interruptionEnded)
        await twice.pass(seconds: 5)
        twice.time.expire()
        twice.audio.onEvent?(.interruptionBegan)
        await twice.settle()
        precondition(twice.time.held == [2], "\(twice.time.log)")
        twice.center.setEnabled(false)
        await twice.settle()
        precondition(twice.time.held.isEmpty && twice.time.log == ["begin 1", "end 1", "begin 2", "end 2"], "\(twice.time.log)")
        // iOS has none to give: nothing to give back, and the next one is asked for all the same.
        let none = await away()
        none.time.empty = true
        none.audio.onEvent?(.interruptionBegan)
        none.time.empty = false
        none.audio.onEvent?(.interruptionEnded)
        await none.wait { none.center.state == .listening }
        precondition(none.time.log == ["none", "begin 1", "end 1"], "\(none.time.log)")
    }

    /// iOS's side of the time it gives.
    @MainActor final class BackgroundTime {
        private(set) var log: [String] = [], held: [Int] = []
        var empty = false
        private var last = 0, handlers: [Int: @MainActor () -> Void] = [:]

        func begin(_ expired: @escaping @MainActor () -> Void) -> Int? {
            if empty { log.append("none"); return nil }
            last += 1
            log.append("begin \(last)"); held.append(last); handlers[last] = expired
            return last
        }
        func end(_ task: Int) { log.append("end \(task)"); held.removeAll { $0 == task }; handlers[task] = nil }
        func expire() { handlers.values.forEach { $0() } }
    }

    /// iOS left out the end of the call. It is asked each minute, and at once when he opens the app.
    static func aCallWithoutAnEnd() async {
        for opens in [false, true] {
            let rig = Rig()
            rig.center.appPhase(.active)
            await rig.wait { rig.center.state == .listening }
            rig.center.appPhase(.background)
            rig.audio.onEvent?(.callBegan); rig.audio.onEvent?(.interruptionBegan)
            await rig.pass(seconds: 125)
            precondition(rig.center.state == .paused(.call) && rig.audio.resumedAt.isEmpty && rig.audio.callChecks == 2, "\(rig.audio.callChecks)")
            rig.audio.callIsOver = true
            if opens { rig.center.appPhase(.active) } else { await rig.pass(seconds: 60) }
            await rig.wait { rig.center.state == .listening }
            precondition(rig.audio.callChecks == 3 && rig.audio.resumedAt.count == 1 && rig.notices.isEmpty)
        }
    }

    static func restartsBackOff() async {
        let rig = Rig()
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        for _ in 0..<4 {
            rig.audio.onEvent?(.stalled); rig.audio.onEvent?(.stalled); rig.audio.onEvent?(.engineStopped)
            await rig.pass(seconds: 5)
        }
        precondition(rig.audio.restartedAt == [0, 6_000, 12_000, 19_000], "at once, then 1, 2 and 4 s after it stopped: \(rig.audio.restartedAt)")
        await rig.settle()
        let rows = rig.rows.compactMap { row in (row["e"] as? String).flatMap { ["stall", "restart"].contains($0) ? "\($0) \(row["n"]!)" : nil } }
        precondition(rows == ["stall 1", "restart 1", "stall 2", "restart 2", "stall 3", "restart 3", "stall 4", "restart 4"], "\(rows)")
        precondition(rig.states == [.arming, .listening], "listening all along")
        // The restart fails: that is P4 now.
        await rig.pass(seconds: 60)
        rig.audio.restartFault = .noBuffers
        rig.audio.onEvent?(.engineStopped)
        await rig.wait { rig.states.suffix(2) == [.paused(.interrupted), .listening] }
        precondition(rig.audio.log.suffix(2) == ["restart", "resume"])
    }

    static func heartbeatByAudio() async {
        let rig = Rig(beatEvery: 2)
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        rig.center.appPhase(.background)
        rig.audio.readings.buffers = 20
        rig.audio.readings.otherAudio = true
        rig.date += 2
        await rig.hear(seconds: 2.1)
        await rig.wait { rig.beats.count == 1 }
        rig.audio.readings.buffers = 55
        rig.date += 598
        await rig.hear(seconds: 2)
        await rig.wait { rig.beats.count == 2 }
        await rig.pass(seconds: 3_600)
        precondition(rig.beats.count == 2, "no audio, no heartbeat: time alone does not make one")
        precondition(rig.beats.map { $0["up"] as! Int } == [2, 600] && rig.beats.map { $0["bufs"] as! Int } == [20, 35], "counts are since the beat before")
        let beat = rig.beats[0]
        precondition(beat["state"] as? String == "listening" && beat["batt"] as? Int == 80 && beat["other"] as? Bool == true && beat["mem_mb"] as? Int == 200)
    }
}

// MARK: tuning, borrowers, failures

extension StandbyCenterTests {
    static func tuningFromTheMac() async {
        let rig = Rig()
        rig.tuning = #"{"v":1,"tuning":{"threshold":-0.7,"lead_ms":100,"recipe":"par_mix_hq"}}"#
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening && rig.tuningReads == 1 && rig.defaults.data(forKey: "hm.standby.tuning") != nil }
        await rig.settle()
        let stored = rig.defaults.data(forKey: "hm.standby.tuning")!
        precondition(stored == Data(rig.tuning.utf8), "kept as it came")
        precondition(rig.audio.log == ["arm par_mix"], "P2: a new recipe waits for the next arming")
        precondition(rig.center.state == .listening && rig.prepared.suffix(1).map(\.threshold) == [-0.7], "the detection keys take hold now")
        let from = rig.center.audio(after: WakeEvent(score: 0, phraseEnd: 3_200, variant: 0, look: 1, lookMs: 1))
        rig.audio.hear(4_000)
        rig.center.appPhase(.background); rig.center.appPhase(.active)
        await rig.wait { rig.tuningReads == 2 }
        rig.center.setEnabled(false)
        var first: Float?
        for await piece in from { first = first ?? piece.first }
        precondition(first == 1_600, "the lead comes from the tuning")
        rig.center.setEnabled(true)
        await rig.wait { rig.center.state == .listening }
        precondition(rig.audio.log == ["arm par_mix", "disarm", "arm par_mix"], "this build has no recipe of the name the Mac still sends")
        // The Mac may ask for a longer lead than the conversation can take the phrase out of (section 8).
        for (asked, used) in [(500, 300), (301, 300), (300, 300), (0, 0)] {
            let long = Rig(stored: #"{"v":1,"tuning":{"lead_ms":\#(asked)}}"#)
            long.features = ["standby_v1"]
            long.center.appPhase(.active)
            await long.wait { long.center.state == .listening }
            long.audio.hear(16_000)
            let stream = long.center.audio(after: WakeEvent(score: 0, phraseEnd: 12_000, variant: 0, look: 1, lookMs: 1))
            long.center.setEnabled(false)
            var start: Float?
            for await piece in stream { start = start ?? piece.first }
            precondition(start == Float(12_000 - used * 16), "\(asked) ms: from \(String(describing: start))")
        }
        // A Mac without the route is not asked for it, and a failed request keeps what is known.
        let old = Rig(stored: #"{"v":1,"tuning":{"threshold":-0.5}}"#)
        old.features = ["standby_v1"]
        old.center.appPhase(.active)
        await old.wait { old.center.state == .listening }
        await old.settle()
        precondition(old.tuningReads == 0 && old.prepared.map(\.threshold) == [-0.5] && old.bodies.isEmpty, "and gets no rows it would refuse")
    }

    static func borrowersAndCalls() async {
        let rig = Rig()
        rig.center.borrowersChanged(true)  // voice mode runs when he opens the app
        rig.center.appPhase(.active)
        await rig.settle()
        precondition(rig.audio.log.isEmpty && rig.center.state == .off)
        rig.center.borrowersChanged(false)
        await rig.wait { rig.center.state == .listening }
        rig.center.borrowersChanged(true)
        precondition(rig.center.state == .paused(.borrowerBusy))
        rig.center.borrowersChanged(false)
        rig.audio.onEvent?(.callBegan)
        precondition(rig.center.state == .paused(.call) && rig.center.reason != nil)
        rig.audio.onEvent?(.interruptionBegan); rig.audio.onEvent?(.interruptionEnded)
        await rig.settle()
        precondition(!rig.audio.log.contains("resume"), "not during the call")
        rig.audio.onEvent?(.callEnded)
        await rig.wait { rig.center.state == .listening }
        rig.audio.onEvent?(.routeChanged)
        precondition(rig.audio.log == ["arm par_mix", "halt", "resume", "route"])
    }

    /// He types another phrase in Settings: while listening it takes hold at once, and one that settles what was missing arms.
    static func anotherPhrase() async {
        let rig = Rig()
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        let before = rig.prepared.count
        rig.center.phraseChanged()
        await rig.wait { rig.prepared.count == before + 1 }
        await rig.settle()
        precondition(rig.states == [.arming, .listening] && rig.detectors == 1 && rig.audio.log == ["arm par_mix"])
        let stuck = Rig()
        stuck.lacking = [.phrase]
        stuck.center.appPhase(.active)
        await stuck.wait { stuck.center.need == .phrase }
        stuck.lacking = []
        stuck.center.phraseChanged()
        await stuck.wait { stuck.center.state == .listening }
    }

    static func detectorFailure() async {
        let rig = Rig(detectorError: NSError(domain: "wake", code: 7))
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .failed(.detector) }
        precondition(rig.audio.log == ["arm par_mix", "disarm"], "no microphone held for a detector that cannot listen")
        await rig.settle()
        let errors = rig.rows.filter { $0["e"] as? String == "error" }
        precondition(errors.count == 1 && errors[0]["at"] as? String == "detector" && errors[0]["code"] as? Int == 7 && errors[0]["fourcc"] == nil)
        precondition(rig.rows.last?["why"] as? String == "failed")
    }

    /// Section 6: the alarm is two heartbeats ahead from the first moment, and only heartbeats move it.
    static func stoppedWithoutAWord() async {
        let rig = Rig(enabled: false, beatEvery: 2)
        rig.center.appPhase(.active)
        await rig.settle()
        precondition(rig.alarms.isEmpty, "off: nothing is asked of the phone's notifications")
        rig.center.setEnabled(true)
        await rig.wait { rig.center.state == .listening }
        precondition(rig.alarms == [.set(after: 4), .clear, .set(after: 4)], "set with the microphone, not 10 minutes later: \(rig.alarms)")
        rig.center.appPhase(.background)
        for count in 1...2 {
            rig.alarms = []
            await rig.hear(seconds: 2.1)
            await rig.wait { rig.beats.count == count }
            await rig.settle()
            precondition(rig.alarms == [.clear, .set(after: 4)], "\(rig.alarms)")
        }
        rig.alarms = []
        await rig.pass(seconds: 3_600)
        precondition(rig.alarms.isEmpty, "no audio: nothing moves it any more, and iOS shows it")
        rig.center.setEnabled(false)
        precondition(rig.alarms == [.off])
        await rig.settle()
        precondition(rig.alarms == [.off])

        // iOS can mute an app's microphone and hand out exact zeros. Audio like that proves nothing either.
        let muted = Rig(beatEvery: 2)
        muted.center.appPhase(.active)
        await muted.wait { muted.center.state == .listening }
        for (count, zeros, moves) in [(1, 20, false), (2, 20, false), (3, 5, true)] {
            muted.alarms = []
            muted.audio.readings.buffers += 20
            muted.audio.readings.zeroBuffers += zeros
            await muted.interval()
            await muted.wait { muted.beats.count == count }
            await muted.settle()
            precondition(muted.alarms.isEmpty != moves, "heartbeat \(count): \(muted.alarms)")
        }

        // The detector answers no more: the microphone alone is no heartbeat.
        let stuck = Rig(beatEvery: 2, stuckAfter: 1)
        stuck.center.appPhase(.active)
        await stuck.wait { stuck.center.state == .listening }
        stuck.alarms = []
        await stuck.interval(heard: 1)
        await stuck.settle()
        precondition(stuck.alarms.isEmpty, "\(stuck.alarms)")

        // The microphone does not come back: one notice, and the alarm goes. It listens again: both are taken back.
        let lost = Rig(beatEvery: 2)
        lost.center.appPhase(.active)
        await lost.wait { lost.center.state == .listening }
        lost.center.appPhase(.background)
        lost.audio.resumeFault = .categoryLost
        lost.alarms = []
        lost.audio.onEvent?(.interruptionBegan); lost.audio.onEvent?(.interruptionEnded)
        await lost.wait { lost.center.state == .paused(.needsForeground) }
        precondition(lost.notices == [true] && lost.alarms == [.off], "never both: \(lost.alarms)")
        lost.center.appPhase(.active)
        await lost.wait { lost.center.state == .listening }
        precondition(lost.notices == [true, false] && lost.alarms == [.off, .set(after: 4), .set(after: 4), .clear, .set(after: 4)], "\(lost.alarms)")

        // His Mac asks for fewer heartbeats: the alarm moves with them at once, or it would come before the next one.
        let slower = Rig()
        slower.tuning = #"{"v":1,"tuning":{"beat_every_s":3000}}"#
        slower.center.appPhase(.active)
        await slower.wait { slower.center.state == .listening && slower.tuningReads == 1 }
        await slower.settle()
        precondition(slower.alarms.first == .set(after: 1_200) && slower.alarms.last == .set(after: 6_000), "\(slower.alarms)")
    }

    /// Sections 7 and 15: failed looks are counted and reported, and Standby never says it listens over a dead detector.
    static func aDetectorThatDies() async {
        func errors(_ rig: Rig) -> [String] {
            rig.rows.filter { $0["e"] as? String == "error" }.map { "\($0["fourcc"] ?? "") \($0["at"] ?? "")" }
        }
        // Some looks fail: a row for the heartbeat, and it goes on.
        let some = Rig(beatEvery: 2, dying: .sometimes)
        some.center.appPhase(.active)
        await some.wait { some.center.state == .listening }
        for count in 1...3 {
            await some.interval()
            await some.wait { some.beats.count == count && errors(some).count == count }
        }
        precondition(errors(some) == Array(repeating: "look detector", count: 3) && some.states == [.arming, .listening] && some.prepared.count == 1, "\(some.rows)")

        // Every look fails, before and after it was made ready again: over, and he is told at once.
        let dead = Rig(beatEvery: 2, dying: .always)
        dead.center.appPhase(.active)
        await dead.wait { dead.center.state == .listening }
        dead.center.appPhase(.background)
        await dead.interval()
        await dead.wait { dead.prepared.count == 2 && dead.center.state == .listening }
        precondition(dead.states == [.arming, .listening, .arming, .listening] && !dead.alarms.contains(.ring), "\(dead.states)")
        await dead.interval()
        await dead.wait { dead.center.state == .failed(.detector) }
        precondition(dead.alarms.last == .ring && dead.alarms.filter { $0 == .ring }.count == 1 && dead.center.reason != nil && dead.notices.isEmpty)
        precondition(dead.audio.log == ["arm par_mix", "disarm"] && dead.awake.last == false, "\(dead.audio.log)")
        await dead.settle()
        precondition(errors(dead) == ["look detector", "look detector"] && dead.rows.last?["e"] as? String == "disarm" && dead.rows.last?["why"] as? String == "failed")
        // The next opening starts from the beginning.
        dead.center.appPhase(.active)
        await dead.wait { dead.center.state == .listening }
        precondition(dead.detectors == 2)

        // The new start helps. What failed before it is not held against it, though the next interval is quiet.
        let saved = Rig(beatEvery: 2, dying: .untilPrepared)
        saved.center.appPhase(.active)
        await saved.wait { saved.center.state == .listening }
        for count in 1...4 {
            await saved.interval()
            await saved.wait { saved.beats.count == count && saved.center.state == .listening }
            await saved.settle()
            precondition(saved.center.state == .listening, "\(count): \(saved.center.state)")
        }
        await saved.settle()
        precondition(saved.prepared.count == 2 && errors(saved) == ["look detector"] && saved.states == [.arming, .listening, .arming, .listening],
                     "\(saved.prepared.count) \(errors(saved)) \(saved.states) \(saved.beats.map { $0["looks"]! })")

        // It hangs in an inference: no answer for a whole heartbeat is as good as a look that failed.
        let hung = Rig(beatEvery: 2, stuckAfter: 1)
        hung.center.appPhase(.active)
        await hung.wait { hung.center.state == .listening }
        await hung.interval(heard: 1)
        for state in [StandbyState.listening, .arming, .failed(.detector)] {
            await hung.settle()
            precondition(hung.center.state == state, "\(hung.center.state), not \(state)")
            await hung.hear(seconds: 2.1)
        }
        precondition(hung.alarms.last == .ring && errors(hung) == ["hang detector", "hang detector"], "\(errors(hung))")
    }

    @MainActor final class FakeMicrophone: StandbyAudio {
        var onEvent: ((StandbyAudioEvent) -> Void)?
        var onFault: ((StandbyFault, StandbyFault.Site) -> Void)?
        var readings = StandbyReadings(out: .speaker, input: .micBuiltIn, rate: 48_000)
        var armFault: StandbyFault?, resumeFault: StandbyFault?, restartFault: StandbyFault?
        var log: [String] = [], resumedAt: [Int] = [], restartedAt: [Int] = []
        var slow = false, waiting: CheckedContinuation<Void, Never>?
        private(set) var heard: Int64 = 0
        private var sink: (@Sendable ([Float]) -> Void)?
        private let clock: ManualClock
        init(_ clock: ManualClock) { self.clock = clock }

        func arm(_ recipe: StandbyRecipe, samples: @escaping @Sendable ([Float]) -> Void) async -> StandbyFault? {
            log.append("arm " + recipe.id)
            if slow { await withCheckedContinuation { waiting = $0 } }
            if let armFault { if armFault != .notActive { onFault?(armFault, .arm) }; return armFault }
            (sink, heard) = (samples, 0)
            return nil
        }
        /// He has hung up, and iOS did not say so.
        var callIsOver = false
        private(set) var callChecks = 0
        func checkCall() {
            callChecks += 1
            if callIsOver { onEvent?(.callEnded) }
        }
        /// `resumeFault`: what iOS says to the activation. The engine starts once that is good.
        func resume(_ plan: StandbyResumePlan, more: Bool) async -> StandbyTry {
            log.append("resume")
            resumedAt.append(clock.nowMs)
            if resumeFault == .categoryLost { return StandbyTry(hopeless: .categoryLost) }
            return plan.run(more: more, now: { 0 }) { $0 == .activate ? resumeFault : nil }
        }
        func restart() async -> StandbyFault? { log.append("restart"); restartedAt.append(clock.nowMs); return restartFault }
        func checkRoute() { log.append("route") }
        /// Watched from the first moment it can matter, so not while the setting is off.
        private(set) var watched = false
        func watch() { watched = true }
        var onHalt: (() -> Void)?
        func halt() { log.append("halt"); onHalt?() }
        func disarm() { log.append("disarm"); sink = nil }

        /// A take: a moment of a quiet room, a second of him, and quiet again until the take is over.
        func say(quiet: Double = 0.3, voice: Double = 1, after: Double = 0.8) {
            for (seconds, level) in [(quiet, Float(0.001)), (voice, 0.2), (after, 0.001)] {
                let samples = (0..<Int(seconds * 16_000)).map { $0 % 2 == 0 ? level : -level }
                for start in stride(from: 0, to: samples.count, by: 1_600) {
                    let piece = Array(samples[start..<min(start + 1_600, samples.count)])
                    heard += Int64(piece.count)
                    sink?(piece)
                }
            }
        }

        func hear(_ count: Int) {
            let from = heard
            heard += Int64(count)
            sink?((from..<heard).map(Float.init))
        }
    }
}

// MARK: the rig

extension StandbyCenterTests {
    /// Remembers what it was prepared with. The wakes are the script's.
    actor Detector: WakeSpelling {
        /// A look every half second, and the inference of some or all of them throws.
        enum Dying: Sendable { case sometimes, always, untilPrepared }
        private let script: ScriptedWakeDetector, error: Error?, stuckAfter: Double?, dying: Dying?
        private var prepares = 0, asked = 0
        private var stuck: [CheckedContinuation<Void, Never>] = []
        private let prepared: @MainActor @Sendable (WakePhraseSet, WakeTuning) -> Void
        private let spelled: @MainActor @Sendable (Int) -> String?
        init(wakeAt: Int64?, error: Error?, stuckAfter: Double?, dying: Dying?, spelled: @escaping @MainActor @Sendable (Int) -> String?,
             prepared: @escaping @MainActor @Sendable (WakePhraseSet, WakeTuning) -> Void) {
            script = ScriptedWakeDetector(events: wakeAt.map { [WakeEvent(score: -0.2, phraseEnd: $0, variant: 0, look: 2, lookMs: 180)] } ?? [])
            (self.error, self.stuckAfter, self.dying, self.spelled, self.prepared) = (error, stuckAfter, dying, spelled, prepared)
        }
        /// An inference that never comes back holds up everything asked after it.
        private func answer() async {
            guard let stuckAfter, await script.stats().fedSeconds >= stuckAfter else { return }
            await withCheckedContinuation { stuck.append($0) }
        }
        func spell(_ samples: [Float]) async -> String? { await spelled(samples.count) }
        func prepare(_ phrases: WakePhraseSet, tuning: WakeTuning) async throws {
            if let error { throw error }
            prepares += 1
            await prepared(phrases, tuning)
            try await script.prepare(phrases, tuning: tuning)
        }
        func feed(_ samples: [Float]) async -> WakeEvent? {
            let wake = await script.feed(samples)
            await answer()
            return wake
        }
        func reset() async { await script.reset() }
        var fed: Double { get async { await script.stats().fedSeconds } }
        func stats() async -> WakeStats {
            await answer()
            var stats = await script.stats()
            guard let dying else { return stats }
            let looks = Int(stats.fedSeconds * 2)
            switch dying {
            case .sometimes: (stats.looks, stats.failures) = (looks / 2, looks - looks / 2)
            case .always: stats.failures = looks
            // One more look was under way each time it is asked. Made ready again it works, in a room that is quiet at first.
            case .untilPrepared where prepares < 2: (stats.failures, asked) = (looks + asked, asked + 1)
            case .untilPrepared: stats.looks = max(0, looks - 6)
            }
            return stats
        }
    }

    @MainActor final class Rig {
        static let all = ["voice_v1", "standby_v1", "standby_config_v1", "standby_diagnostics_v1"]

        let clock = ManualClock(), audio: FakeMicrophone, defaults: UserDefaults
        private let suite = "StandbyCenterTests-" + UUID().uuidString
        private(set) var center: StandbyCenter!
        var features = Rig.all
        /// What this phone or this Mac does not have.
        var lacking: Set<StandbyNeed> = []
        private var reachable: Bool { !lacking.contains(.unreachable) }
        var tuning = #"{"v":1,"tuning":{}}"#
        var date = Date(timeIntervalSince1970: 1_798_160_000)
        var situation = StandbySituation()
        private(set) var situations = 0
        var holdReads = false, heldRead: CheckedContinuation<BridgeCapabilities?, Never>?
        private(set) var detector: Detector?
        private(set) var reads = 0, tuningReads = 0, detectors = 0, stops = 0
        private(set) var states: [StandbyState] = [], wakes: [WakeEvent] = [], prepared: [WakeTuning] = [], phrases: [WakePhraseSet] = []
        /// What the wake model makes of the next takes, and how many samples each had.
        var spellings: [String?] = [], takes: [Int] = []
        private(set) var bodies: [[String: Any]] = [], notices: [Bool] = [], awake: [Bool] = []
        let time = BackgroundTime()
        var alarms: [StandbyAlarm] = []
        /// Each conversation ends when the test says so, in the task it was started in, as in the app.
        var holdsConversations = false, heldConversations: [CheckedContinuation<StandbyConversationEnd, Never>] = []

        var rows: [[String: Any]] { bodies.flatMap { $0["rows"] as! [[String: Any]] } }
        var beats: [[String: Any]] { rows.filter { $0["e"] as? String == "beat" } }

        init(enabled: Bool = true, wakeAt: Int64? = nil, beatEvery: Double? = nil, detectorError: Error? = nil, stuckAfter: Double? = nil,
             dying: Detector.Dying? = nil, stored: String? = nil) {
            audio = FakeMicrophone(clock)
            defaults = UserDefaults(suiteName: suite)!
            defaults.set(enabled, forKey: "hm.standby.enabled")
            if let stored { defaults.set(Data(stored.utf8), forKey: "hm.standby.tuning") }
            let reporter = StandbyReporter(version: "1.1.1", build: "101", post: { [weak self] in
                { body in await MainActor.run { self?.bodies.append(body) } }
            }, wait: { _ in })
            var deps = StandbyDependencies(
                audio: audio, settings: StandbySettings(defaults: defaults), clock: clock, reporter: reporter,
                makeDetector: { [unowned self] in
                    detectors += 1
                    let made = Detector(wakeAt: wakeAt, error: detectorError, stuckAfter: stuckAfter, dying: dying, spelled: { [weak self] count in
                        guard let self else { return nil }
                        takes.append(count)
                        return spellings.isEmpty ? nil : spellings.removeFirst()
                    }, prepared: { [weak self] in self?.phrases.append($0); self?.prepared.append($1) })
                    detector = made
                    return made
                },
                checks: StandbyChecks(
                    signedIn: { [unowned self] in !lacking.contains(.signIn) }, phraseUsable: { [unowned self] in !lacking.contains(.phrase) },
                    microphoneAllowed: { [unowned self] in !lacking.contains(.microphone) },
                    voiceModelsInstalled: { [unowned self] in !lacking.contains(.voiceModels) },
                    wakeModelsInstalled: { [unowned self] in !lacking.contains(.wakeModels) },
                    consentGiven: { [unowned self] in reachable ? !lacking.contains(.aiConsent) : nil }),
                capabilities: { [unowned self] in
                    reads += 1
                    if holdReads { return await withCheckedContinuation { heldRead = $0 } }
                    let listed = lacking.contains(.bridge) ? ["voice_v1"] : features
                    return reachable ? BridgeCapabilities(features: listed, deviceID: "phone", manageDevices: false) : nil
                },
                tuning: { [unowned self] in
                    tuningReads += 1
                    guard reachable else { throw APIError.badResponse }
                    return Data(tuning.utf8)
                },
                converse: { [unowned self] in
                    wakes.append($0)
                    guard holdsConversations else { return }
                    center.conversationEnded(await withCheckedContinuation { heldConversations.append($0) })
                })
            deps.stopBorrowers = { [unowned self] in stops += 1 }
            deps.notice = { [unowned self] in notices.append($0) }
            deps.alarm = { [unowned self] in alarms.append($0) }
            let allowance = StandbyAllowance(begin: { [time] in time.begin($0) }, end: { [time] in time.end($0) })
            deps.stayAwake = { [unowned self] in awake.append($0); allowance.keep($0) }
            deps.vitals = { StandbyVitals(battery: 80, charging: false, thermal: .fair, lowPower: false, memoryMB: 200) }
            deps.now = { [unowned self] in date }
            deps.situation = { [unowned self] in situations += 1; return situation }
            deps.beatEvery = beatEvery
            center = StandbyCenter(deps)
            center.onTransition = { [unowned self] in states.append($0) }
        }

        deinit { defaults.removePersistentDomain(forName: suite) }

        /// Lets every task that can run do so. Time stands still.
        func settle() async {
            for _ in 0..<20 { await Task.yield(); try? await Task.sleep(for: .microseconds(300)) }
        }

        func wait(_ line: Int = #line, until done: () -> Bool) async {
            for _ in 0..<4_000 {
                if done() { return }
                await Task.yield()
                try? await Task.sleep(for: .microseconds(500))
            }
            preconditionFailure("line \(line): still waiting. State \(center.state), need \(String(describing: center.need)), audio \(audio.log)")
        }

        /// Moves the clock in tenths of a second and lets the tasks run in between.
        func pass(seconds: Double) async {
            await settle()
            for _ in 0..<Int((seconds * 10).rounded()) {
                clock.advance(by: 100)
                for _ in 0..<12 { await Task.yield() }
            }
            await settle()
        }

        /// Tap-sized pieces until something happened, each once the detector has had the one before. On a busy Mac it can wait
        /// long for its turn, and a pace in milliseconds would outrun it.
        func hear(_ line: Int = #line, until done: () -> Bool) async {
            for _ in 0..<600 where !done() {
                let before = await detector?.fed
                audio.hear(1_600)
                for _ in 0..<200 {
                    try? await Task.sleep(for: .microseconds(500))
                    if done() { break }
                    if await detector?.fed != before { break }
                }
            }
            precondition(done(), "line \(line): 60 s of audio and it did not happen")
        }

        func hear(seconds: Double) async {
            for _ in 0..<Int((seconds * 10).rounded()) { audio.hear(1_600); try? await Task.sleep(for: .milliseconds(1)) }
        }

        /// The audio up to the next heartbeat with `beatEvery` 2. The detector has heard so much of it before that comes.
        func interval(heard: Double = 1.4) async {
            let before = await detector!.fed
            await hear(seconds: 1.5)
            for _ in 0..<4_000 where await detector!.fed < before + heard { try? await Task.sleep(for: .microseconds(500)) }
            await hear(seconds: 0.6)
        }
    }
}

// MARK: teaching it his voice

extension StandbyCenterTests {
    /// He taps and says it once.
    static func take(_ teacher: StandbyTeacher, _ rig: Rig, _ line: Int = #line, _ sound: @MainActor (FakeMicrophone) -> Void = { $0.say() }) async {
        await rig.wait(line) { teacher.stage == .ready }
        teacher.take()
        precondition(teacher.stage == .recording, "line \(line)")
        await rig.settle()  // the take listens before he speaks
        sound(rig.audio)
        await rig.wait(line) { teacher.stage != .recording && teacher.stage != .spelling }
    }

    static func variants(_ rig: Rig) -> [String]? { rig.defaults.stringArray(forKey: "hm.standby.variants") }

    /// Acceptance 2: one input, no session call, and the phrase he keeps saying starts no conversation.
    static func teachingWhileItListens() async {
        let rig = Rig(wakeAt: 8_000)  // the script wakes half a second into whatever the detector is fed
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        rig.spellings = ["hey promethius", "hey prometheus", "hey promethius", "hey promesus", "they prometheus"]
        let teacher = rig.center.makeTeacher()
        teacher.begin(); teacher.begin()
        await rig.wait { teacher.stage == .ready }
        precondition(rig.center.state == .paused(.borrowerBusy))
        for (count, outcome) in [WakeEnrollment.Outcome.learned("hey promethius"), .known("hey prometheus"), .known("hey promethius"), .learned("hey promesus")].enumerated() {
            await take(teacher, rig)
            precondition(teacher.last == outcome && teacher.takes.count == count + 1 && teacher.stage == .ready, "\(count): \(String(describing: teacher.last))")
        }
        await take(teacher, rig)
        precondition(teacher.stage == .done && teacher.takes == ["hey promethius", "hey prometheus", "hey promethius", "hey promesus", "they prometheus"])
        precondition(variants(rig) == ["hey promethius", "hey promesus", "they prometheus"], "each once, and not what he typed")
        precondition(rig.takes.count == 5 && rig.takes.allSatisfy { abs($0 - 30_400) <= 1_600 }, "a take ends 0.6 s after him: \(rig.takes)")
        await rig.wait { rig.phrases.last?.variants == variants(rig) }
        await rig.settle()
        precondition(rig.wakes.isEmpty && rig.audio.log == ["arm par_mix"] && rig.detectors == 1, "\(rig.audio.log)")
        precondition(rig.states == [.arming, .listening, .paused(.borrowerBusy), .listening])
        await rig.hear(until: { rig.wakes.count == 1 })
    }

    static func teachingWhileOff() async {
        let rig = Rig(enabled: false, wakeAt: 8_000)
        rig.center.appPhase(.active)
        rig.spellings = Array(repeating: "hey promethius", count: 5)
        let teacher = rig.center.makeTeacher()
        precondition(!rig.audio.watched && rig.audio.log.isEmpty && rig.detectors == 0, "the screen alone touches nothing")
        teacher.begin()
        for _ in 0..<5 { await take(teacher, rig) }
        precondition(teacher.stage == .done && rig.audio.log == ["arm par_mix", "disarm"] && rig.stops == 1, "\(rig.audio.log)")
        await rig.settle()
        precondition(rig.center.state == .off && rig.states.isEmpty && rig.wakes.isEmpty && rig.detectors == 1 && variants(rig) == ["hey promethius"])
        precondition(rig.reads == 0 && rig.bodies.isEmpty && rig.audio.log.count == 2, "it stays off, and nothing goes to the Mac")
        // Turned on in the middle of a lesson: the lesson keeps the microphone, and Standby arms for itself after it.
        let later = Rig(enabled: false)
        later.center.appPhase(.active)
        later.spellings = ["hey promethius"]
        let other = later.center.makeTeacher()
        other.begin()
        await take(other, later)
        later.center.setEnabled(true)
        await later.settle()
        precondition(later.audio.log == ["arm par_mix"] && later.center.state == .off)
        other.close()
        await later.wait { later.center.state == .listening }
        precondition(later.audio.log == ["arm par_mix", "disarm", "arm par_mix"] && later.phrases.last?.variants == ["hey promethius"])
    }

    static func takesThatTeachNothing() async {
        let rig = Rig(enabled: false)
        rig.center.appPhase(.active)
        rig.spellings = [nil, nil, "the weather is fine", "hey promethius"]
        let teacher = rig.center.makeTeacher()
        teacher.begin()
        await take(teacher, rig) { $0.say(quiet: 3.2, voice: 0, after: 0) }
        precondition(teacher.last == .refused(.nothingHeard) && abs(rig.takes[0] - 48_000) <= 1_600, "3 s and no longer")
        await take(teacher, rig)
        precondition(teacher.last == .refused(.unusable(nil)))
        await take(teacher, rig)
        precondition(teacher.last == .refused(.unlike) && teacher.takes.isEmpty && rig.defaults.object(forKey: "hm.standby.takes") == nil && variants(rig) == nil)
        await take(teacher, rig)
        precondition(teacher.last == .learned("hey promethius") && teacher.takes.count == 1 && teacher.stage == .ready)
        // The microphone falls silent, as when another app takes it: the lesson says so and lets go.
        teacher.take()
        rig.clock.advance(by: 4_400)
        precondition(teacher.stage == .recording)
        rig.clock.advance(by: 100)
        precondition(teacher.stage == .stopped(.microphone) && rig.audio.log == ["arm par_mix", "disarm"] && teacher.takes.count == 1)
        rig.spellings = ["hey promesus"]
        teacher.begin()
        await take(teacher, rig)
        precondition(teacher.takes == ["hey promethius", "hey promesus"], "and he goes on where he was")
        teacher.close()
        precondition(teacher.stage == .closed && rig.audio.log.suffix(2) == ["arm par_mix", "disarm"])
    }

    static func aLessonHeLeaves() async {
        // While the microphone starts: what comes back late opens nothing.
        let early = Rig(enabled: false)
        early.center.appPhase(.active)
        early.audio.slow = true
        let first = early.center.makeTeacher()
        first.begin()
        await early.wait { early.audio.waiting != nil }
        first.close()
        precondition(first.stage == .closed && early.audio.log == ["arm par_mix", "disarm"])
        early.audio.waiting?.resume()
        await early.settle()
        precondition(first.stage == .closed && early.audio.log == ["arm par_mix", "disarm"])
        // In the middle of a take: it is not spelled.
        early.audio.slow = false
        first.begin()
        await early.wait { first.stage == .ready }
        first.take()
        early.audio.say(after: 0.2)
        first.close()
        await early.settle()
        precondition(first.stage == .closed && early.takes.isEmpty && early.audio.log.suffix(2) == ["arm par_mix", "disarm"])
        // It was arming when he began: one arming serves both.
        let arming = Rig()
        arming.audio.slow = true
        arming.center.appPhase(.active)
        await arming.wait { arming.audio.waiting != nil }
        let second = arming.center.makeTeacher()
        second.begin()
        await arming.settle()
        precondition(second.stage == .opening && arming.center.state == .arming)
        arming.audio.waiting?.resume()
        await arming.wait { second.stage == .ready }
        precondition(arming.audio.log == ["arm par_mix"] && arming.detectors == 1)
        // He signs out during a take: Standby lets go, and the lesson with it.
        second.take()
        arming.center.gatewayWillChange(signingOut: true)
        arming.lacking = [.signIn]
        await arming.wait { second.stage == .stopped(.microphone) }
        await arming.settle()
        precondition(arming.audio.log == ["arm par_mix", "disarm"] && arming.center.state == .off && arming.center.need == .signIn)
    }

    static func aLessonThatCannotStart() async {
        typealias Problem = StandbyTeacher.Problem
        func stage(of rig: Rig, _ line: Int = #line) async -> StandbyTeacher.Stage {
            let teacher = rig.center.makeTeacher()
            teacher.begin()
            await rig.wait(line) { teacher.stage != .opening }
            return teacher.stage
        }
        for (need, problem) in [(StandbyNeed.phrase, Problem.phrase), (.microphone, .microphoneOff), (.wakeModels, .modelMissing)] {
            let rig = Rig(enabled: false)
            rig.center.appPhase(.active)
            rig.lacking = [need]
            let stage = await stage(of: rig)
            precondition(stage == .stopped(problem) && rig.audio.log.isEmpty && rig.detectors == 0, "\(need)")
        }
        let call = Rig(enabled: false), voice = Rig(enabled: false)
        call.audio.onEvent?(.callBegan)
        voice.center.borrowersChanged(true)
        for rig in [call, voice] {
            let stage = await stage(of: rig)
            precondition(stage == .stopped(.busy) && rig.audio.log.isEmpty)
        }
        let talking = Rig(wakeAt: 8_000)
        talking.center.appPhase(.active)
        await talking.wait { talking.center.state == .listening }
        await talking.hear(until: { talking.wakes.count == 1 })
        let during = await stage(of: talking)
        precondition(during == .stopped(.busy) && talking.center.state == .conversation && talking.audio.log == ["arm par_mix"], "his conversation goes on")
        let broken = Rig(enabled: false, detectorError: NSError(domain: "wake", code: 7))
        broken.center.appPhase(.active)
        let model = await stage(of: broken)
        precondition(model == .stopped(.model) && broken.audio.log.isEmpty, "no microphone for a model that cannot spell")
        let deaf = Rig(enabled: false)
        deaf.center.appPhase(.active)
        deaf.audio.armFault = StandbyFault(code: 561_017_449)
        let microphone = await stage(of: deaf)
        precondition(microphone == .stopped(.microphone) && deaf.audio.log == ["arm par_mix", "disarm"] && deaf.center.state == .off)
    }

    static func teachAgainAndForget() async {
        let rig = Rig()
        // An older build kept the spellings and not the takes: each counts as one.
        rig.defaults.set(["hey promethius", "hey promesus"], forKey: "hm.standby.variants")
        precondition(rig.center.makeTeacher().takes == ["hey promethius", "hey promesus"])
        let old = ["hey promethius", "hey prometheus", "hey promethius", "hey promesus", "hey promesus"]
        rig.defaults.set(old, forKey: "hm.standby.takes")
        rig.center.appPhase(.active)
        await rig.wait { rig.center.state == .listening }
        let teacher = rig.center.makeTeacher()
        rig.spellings = ["turn it up louder", "they prometheus"]
        teacher.begin()
        await take(teacher, rig)
        precondition(teacher.takes == old && variants(rig) == ["hey promethius", "hey promesus"], "nothing is lost before the first good take")
        await take(teacher, rig)
        precondition(teacher.takes == ["they prometheus"] && variants(rig) == ["they prometheus"])
        teacher.close()
        await rig.wait { rig.phrases.last?.variants == ["they prometheus"] && rig.center.state == .listening }
        // Deleted: every take that gave it, at once.
        rig.defaults.set(old, forKey: "hm.standby.takes")
        let again = rig.center.makeTeacher()
        again.forget("hey promethius")
        precondition(again.takes == ["hey prometheus", "hey promesus", "hey promesus"] && variants(rig) == ["hey promesus"])
        await rig.wait { rig.phrases.last?.variants == ["hey promesus"] }
        // The same phrase in other clothes keeps what it learned. Another phrase does not.
        again.change(phrase: "hey PROMETHEUS!")
        precondition(again.takes.count == 3 && variants(rig) == ["hey promesus"] && rig.defaults.string(forKey: "hm.standby.phrase") == "hey PROMETHEUS!")
        again.change(phrase: "Hey Hermes")
        precondition(again.takes.isEmpty && variants(rig) == [])
        await rig.wait { rig.phrases.last == WakePhraseSet(phrase: "Hey Hermes", variants: []) }
        await rig.settle()
        precondition(rig.audio.log == ["arm par_mix"] && rig.center.state == .listening && rig.detectors == 1)
    }
}
