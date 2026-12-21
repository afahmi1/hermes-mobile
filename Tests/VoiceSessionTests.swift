import Foundation

// Scenarios for VoiceSession; the fakes and `Rig` are in VoiceFakes.swift.

/// One scenario per behavior in docs/voice/CONTRACT.md "Phone behavior", driven through fakes and a fake clock.
@main
struct VoiceSessionTests {
    static let segments = VoiceDemoStream.segments
    static func event(_ json: String) -> Data { VoiceDemoStream.frame(type: 1, payload: Data(json.utf8)) }

    @MainActor static func main() async {
        await fullExchange()
        await bargeIn()
        await stopPhrases()
        await stopTheTask()
        await spokenSteer()
        await echoIsDropped()
        await continuousEchoKeepsPlaying()
        await noEchoProcessingIgnoresMicrophoneUntilPlaybackStops()
        await interruptions()
        await serviceGoesAway()
        await feedback()
        await endpointAndReconnect()
        await naturalPauseRestartsHold()
        await continuationAfterAnEndHint()
        await endOfUtteranceAssist()
        await endOfUtteranceResumedIsCounted()
        await endOfUtteranceKeepsTheOtherPaths()
        await sendNow()
        await touchStopsOnlySpeech()
        await holdToTalk()
        await slowMainActorKeepsEveryCaption()
        print("VoiceSession: ok")
    }

    /// Started, asked a question, heard the reply, back to listening.
    @MainActor static func speakingRig(echoCancellation: Bool = true) async -> Rig {
        let rig = Rig(echoCancellation: echoCancellation)
        await rig.start()
        await rig.say("where did zade put the scroll handler")
        await rig.receive(segments.turnA)
        rig.play("u_ack1")
        rig.play("u_r1", ms: 500)
        return rig
    }

    @MainActor static func fullExchange() async {
        let rig = Rig(pace: .quick)
        await rig.start()
        precondition(rig.recognizer.prepared && rig.progress.contains(0.5), "preparing shows download progress: \(rig.progress)")
        precondition(rig.session.state == .listening && rig.session.voiceSessionID == "vs_test")
        precondition(rig.transport.calls("create").count == 1 && rig.transport.streamCount == 1 && rig.audio.starts == 1)
        rig.speak("where did zade put the scroll handler")
        precondition(rig.session.state == .hearing(partial: "where did zade put the scroll handler"), "\(rig.session.state)")
        rig.quiet(512)
        precondition(rig.recognizer.finishes == 0, "600 ms is not up")
        rig.quiet(256)
        precondition(rig.recognizer.finishes == 1, "a finished sentence ends after 600 ms")
        await rig.drain()
        precondition(rig.chat.sends.count == 1 && rig.chat.sends[0].session == "vs_test")
        precondition(rig.chat.sends[0].text == "Where did Zayd put the scroll handler.", "vocabulary pass: \(rig.chat.sends[0].text)")
        precondition(rig.session.state == .waiting)
        await rig.receive(segments.turnA)
        precondition(rig.audio.begun == ["u_ack1", "u_r1"] && rig.audio.queuedBytes == 45_122, "turn_a's audio queued")
        rig.play("u_ack1")
        precondition(rig.session.state == .speaking(caption: "Checking that now.", utteranceID: "u_ack1"))
        rig.play("u_r1", ms: 500)
        precondition(rig.session.state == .speaking(caption: "I found it. It’s in the scroll handler — café test.", utteranceID: "u_r1"))
        rig.chat.runningTurnID = nil
        rig.play(nil)
        precondition(rig.session.state == .listening, "back to listening: \(rig.session.state)")
        precondition(rig.session.lastReply.map(\.utteranceID) == ["u_r1"], "the reply, not the ack, is kept for feedback")
    }

    @MainActor static func bargeIn() async {
        let rig = await speakingRig()
        rig.recognizer.emit(.speechStarted)
        rig.clock.advance(by: 256)
        rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        precondition(rig.session.gate.candidateAtMs != nil && rig.session.state.isSpeaking, "tentative sound leaves the reply playing")
        precondition(rig.transport.calls("barge").isEmpty && rig.audio.drops == 0, "not confirmed yet")
        rig.recognizer.emit(.partial("use the staging database instead"))
        for _ in 0..<4 {
            rig.clock.advance(by: 256)
            rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        }
        await rig.drain()
        precondition(rig.transport.calls("barge") == [.init(name: "barge", args: ["u_r1", "500"])], "barge once: \(rig.transport.calls)")
        precondition(rig.audio.drops == 1 && rig.audio.position == nil, "unplayed audio dropped, ready for what comes next")
        guard case .hearing = rig.session.state else { preconditionFailure("listening to him: \(rig.session.state)") }
        await rig.receive(segments.turnB)  // u_r2 and its audio come before `flushed`: dropped
        precondition(!rig.audio.begun.contains("u_r2") && rig.audio.queuedBytes == 0, "audio dropped until flushed")
        await rig.receive(event(#"{"type":"sentence_start","index":3,"utterance_id":"u_r3","turn_id":"turn_a","kind":"reply","spoken":"Okay."}"#)
                          + VoiceDemoStream.frame(type: 2, payload: Data(count: 480)))
        precondition(rig.audio.begun.last == "u_r3" && rig.audio.queuedBytes == 480, "audio after flushed plays")
        rig.recognizer.emit(.partial("use the staging database instead"))
        rig.recognizer.willHear("use the staging database instead")
        rig.quiet(2_200)
        await rig.drain()
        precondition(rig.chat.steers == ["Use the staging database instead."], "the barge's words steer the turn")
        precondition(rig.transport.calls("barge").count == 1, "still one barge")
    }

    @MainActor static func stopPhrases() async {
        let idle = Rig()
        await idle.start()
        await idle.say("stop")
        precondition(idle.chat.sends.isEmpty && idle.transport.calls("barge").isEmpty && idle.session.state == .listening,
                     "stop with nothing playing changes nothing")
        let rig = await speakingRig()
        rig.speak("stop", frames: 1)   // too short to qualify for ordinary barge-in
        rig.quiet(2_200)
        await rig.drain()
        precondition(rig.audio.drops == 1 && rig.transport.calls("barge").count == 1, "the reply stops")
        precondition(rig.chat.sends.count == 1 && rig.chat.steers.isEmpty && rig.chat.stops == 0, "no turn, no steer, no stop")
        precondition(rig.session.state == .listening || rig.session.state == .waiting, "\(rig.session.state)")
        await rig.say("goodbye")
        precondition(rig.session.state == .idle && rig.audio.stops == 1 && !rig.recognizer.started, "goodbye ends voice mode")
        precondition(rig.transport.calls("delete").count == 1 && rig.chat.stops == 0, "the turn goes on")
    }

    @MainActor static func stopTheTask() async {
        let rig = Rig()
        await rig.start()
        rig.chat.runningTurnID = "turn_x"
        await rig.say("stop the task")
        precondition(rig.chat.stops == 1, "the existing stop")
        precondition(rig.chat.sends.isEmpty && rig.chat.steers.isEmpty && rig.session.state.isActive)
    }

    @MainActor static func spokenSteer() async {
        let rig = Rig()
        await rig.start()
        rig.chat.runningTurnID = "turn_x"
        await rig.say("use the staging database instead")
        precondition(rig.chat.steers == ["Use the staging database instead."] && rig.chat.sends.isEmpty)
        precondition(rig.chat.steerSessions == ["vs_test"], "the steer names its voice session, for a turn that ends first")
        precondition(rig.transport.calls("attach") == [.init(name: "attach", args: ["turn_x"])], "the reply to it will be spoken")
        precondition(rig.session.state == .waiting, "\(rig.session.state)")
    }

    @MainActor static func echoIsDropped() async {
        let rig = await speakingRig()
        rig.speak("it's in the scroll handler café test", frames: 1)  // the phone hearing itself
        rig.quiet(2_200)
        await rig.drain()
        precondition(rig.chat.sends.count == 1 && rig.chat.steers.isEmpty, "echo never becomes a turn or a steer")
        precondition(rig.transport.calls("barge").isEmpty && rig.audio.drops == 0, "and the reply plays on")
        precondition(rig.session.state == .speaking(caption: "I found it. It’s in the scroll handler — café test.", utteranceID: "u_r1"))
    }

    @MainActor static func continuousEchoKeepsPlaying() async {
        let rig = await speakingRig()
        let bytes = rig.audio.queuedBytes
        rig.recognizer.emit(.speechStarted)
        // One fully voiced input frame per 256 ms for the entire simulated reply, across several gate windows.
        for frame in 1...32 {
            rig.clock.advance(by: 256)
            rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
            if frame > 2 { rig.recognizer.emit(.partial("it's in the scroll handler")) }
            precondition(rig.audio.position?.utteranceID == "u_r1", "continuous echo keeps the same utterance playing")
        }
        await rig.drain()
        precondition(rig.audio.queuedBytes == bytes && rig.audio.drops == 0 && rig.transport.calls("barge").isEmpty,
                     "continuous echo must not cut the reply")
        rig.play(nil)
        precondition(rig.session.gate.candidateAtMs == nil, "drain clears the candidate")
    }

    @MainActor static func noEchoProcessingIgnoresMicrophoneUntilPlaybackStops() async {
        let rig = await speakingRig(echoCancellation: false)
        precondition(rig.session.state.isSpeaking && rig.audio.onSamples == nil)
        rig.speak("use a different database instead")
        rig.recognizer.emit(.final("stop"))
        await rig.drain()
        precondition(rig.audio.drops == 0 && rig.transport.calls("barge").isEmpty && rig.session.state.isSpeaking)
        rig.session.stopReplyAndListen()
        await rig.drain()
        precondition(rig.audio.drops == 1 && rig.audio.onSamples != nil, "touch cuts the reply and reopens capture")

        let drained = await speakingRig(echoCancellation: false)
        drained.play(nil)
        precondition(drained.audio.onSamples != nil, "natural playback drain also reopens capture")
        await drained.say("stop")
        precondition(drained.transport.calls("barge").count == 1, "a spoken stop after the clip still reaches an active turn")
    }

    @MainActor static func interruptions() async {
        let rig = Rig()
        await rig.start()
        rig.audio.onEvent?(.interruptionBegan)
        precondition(rig.session.state == .paused && rig.recognizer.resets == 1, "a call pauses voice mode")
        rig.speak("hello there")
        rig.quiet(1_536)
        await rig.drain()
        precondition(rig.recognizer.finishes == 0 && rig.chat.sends.isEmpty && rig.session.state == .paused, "nothing heard while paused")
        rig.audio.onEvent?(.interruptionEnded(shouldResume: true))
        precondition(rig.session.state == .listening && rig.audio.starts == 2, "it resumes listening")
        rig.appActive = false
        rig.audio.onEvent?(.interruptionBegan)
        rig.audio.onEvent?(.interruptionEnded(shouldResume: false))
        precondition(rig.session.state == .paused, "in the background without the hint it waits for the app")
        rig.session.appBecameActive()
        precondition(rig.session.state == .listening && rig.audio.starts == 3, "and resumes when the app is back")
        await rig.say("what time is it in Tokyo?")
        precondition(rig.chat.sends.count == 1, "and hears again")

        let speaking = await speakingRig()
        let bytes = speaking.audio.queuedBytes
        speaking.audio.onEvent?(.interruptionBegan)
        await speaking.receive(VoiceDemoStream.frame(type: 2, payload: Data(count: 480)))
        precondition(speaking.session.state == .paused && speaking.audio.queuedBytes == bytes + 480)
        speaking.audio.onEvent?(.interruptionEnded(shouldResume: true))
        speaking.audio.onEvent?(.routeChanged)
        await speaking.drain()
        precondition(speaking.audio.drops == 0 && speaking.transport.calls("barge").isEmpty)
        precondition(speaking.session.state.isSpeaking, "a system interruption resumes the same reply without a barge")
    }

    @MainActor static func serviceGoesAway() async {
        let noMic = Rig()
        noMic.micAllowed = false
        await noMic.start()
        precondition(noMic.session.state == .failed(message: "Voice mode needs the microphone. Allow it in Settings > Privacy & Security > Microphone."))
        precondition(noMic.transport.calls.isEmpty && noMic.audio.starts == 0, "no voice session without the microphone")

        let down = Rig()
        down.transport.createError = APIError.http(503, "The speech service on the Mac is not running.")
        await down.start()
        precondition(down.session.state == .failed(message: "The speech service on the Mac is not running."))
        precondition(down.audio.starts == 0 && down.transport.streamCount == 0 && down.chat.sends.isEmpty)

        let rig = await speakingRig()
        await rig.receive(event(#"{"type":"end"}"#))
        precondition(rig.session.state == .idle && rig.audio.stops == 1 && !rig.recognizer.started, "voice mode ends cleanly")
        precondition(rig.session.notice?.contains("chat is unaffected") == true, "\(rig.session.notice ?? "")")
        precondition(rig.chat.stops == 0 && rig.chat.runningTurnID == "turn_a", "the running turn carries on as text")
        rig.recognizer.willHear("are you still there")
        rig.recognizer.emit(.final("are you still there"))
        await rig.drain()
        precondition(rig.chat.sends.count == 1 && rig.chat.steers.isEmpty, "nothing more goes to the chat from voice")

        let gone = Rig()
        await gone.start()
        gone.transport.stream?.finish(throwing: APIError.http(404, "unknown voice session"))
        await gone.drain()
        precondition(gone.session.state == .idle && gone.session.notice?.contains("closed the voice session") == true)
    }

    @MainActor static func feedback() async {
        let rig = await speakingRig()
        rig.session.feedback(.misheard)
        rig.session.repeatLast()
        await rig.drain()
        // Two taps are two separate requests, and the bridge may get them in either order. Inside "say that again"
        // the order is fixed: `repeat` goes first, then the reply is spoken again.
        let calls = rig.transport.calls, feedback = rig.transport.calls("feedback")
        let misheard = FakeTransport.Call(name: "feedback", args: ["misheard", "u_r1"])
        let again = FakeTransport.Call(name: "feedback", args: ["repeat", "u_r1"])
        precondition(feedback.count == 2 && feedback.contains(misheard) && feedback.contains(again), "\(calls)")
        precondition(rig.transport.calls("say") == [.init(name: "say", args: ["I found it. It’s in the scroll handler — café test.", "notice"])],
                     "say that again re-speaks the reply")
        precondition(calls.firstIndex(of: again)! < calls.firstIndex { $0.name == "say" }!, "repeat is sent before the reply is re-spoken: \(calls)")
    }

    @MainActor static func endpointAndReconnect() async {
        let rig = Rig(pace: .quick)
        await rig.start()
        rig.speak("check the logs and")
        rig.quiet(1_280)
        precondition(rig.recognizer.finishes == 0, "a trailing sentence waits")
        rig.quiet(256)
        precondition(rig.recognizer.finishes == 1, "1400 ms after it trails off")
        await rig.drain()
        rig.recognizer.emit(.speechStarted)
        for _ in 0..<117 {
            rig.clock.advance(by: 256)
            rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        }
        precondition(rig.recognizer.finishes == 1, "under 30 s")
        rig.clock.advance(by: 256)
        rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        precondition(rig.recognizer.finishes == 2, "30 s at most, even mid-word")
        await rig.drain()

        rig.transport.stream?.finish()  // the connection dropped without `end`
        await rig.drain()
        rig.clock.advance(by: 499)
        precondition(rig.transport.streamCount == 1)
        rig.clock.advance(by: 1)
        await rig.drain()
        precondition(rig.transport.streamCount == 2 && rig.session.state.isActive, "a new reader replaces the old one")
    }

    @MainActor static func naturalPauseRestartsHold() async {
        let rig = Rig()
        await rig.start()
        rig.speak("check the logs")
        rig.quiet(900)
        precondition(rig.recognizer.finishes == 0 && rig.chat.sends.isEmpty)
        let firstHold = rig.session.silenceHold
        precondition(firstHold?.deadlineMs == rig.clock.nowMs + 200)
        precondition((firstHold?.remaining(at: rig.clock.nowMs) ?? 1) < 0.2)
        rig.recognizer.emit(.speechStarted)
        precondition(rig.session.silenceHold == nil, "the drain disappears as soon as speech resumes")
        rig.recognizer.emit(.partial("check the logs for today"))
        rig.recognizer.willHear("check the logs for today")
        rig.quiet(256)
        let secondHold = rig.session.silenceHold
        precondition(secondHold?.deadlineMs == rig.clock.nowMs + 844)
        precondition((secondHold?.remaining(at: rig.clock.nowMs) ?? 0) > 0.75, "the next pause starts a fresh drain")
        rig.quiet(843)
        await rig.drain()
        precondition(rig.recognizer.finishes == 0 && rig.chat.sends.isEmpty, "speech restarts the full hold")
        rig.quiet(1)
        await rig.drain()
        precondition(rig.recognizer.finishes == 1 && rig.chat.sends.map(\.text) == ["Check the logs for today."])
        precondition(rig.session.silenceHold == nil)
        rig.session.end()
        await rig.drain()
    }

    /// An early hint on a complete-sounding prefix must not flush the recognizer before the next words.
    /// A steer after a prefix send is not equivalent: resetting mid-phrase can lose the first word.
    @MainActor static func continuationAfterAnEndHint() async {
        let complete = "check the logs for today"
        for (pace, prefix, pause, full) in [
            (VoiceReplyPace.quick, "check the logs", 250, complete),
            (.natural, "check the logs", 250, complete),
            (.natural, "check the logs", 700, complete),
            (.natural, "check the logs", 825, complete),  // observed gap between VAD frames for a 700 ms pause
            (.natural, "check the logs and", 1_024, "check the logs and look for warnings"),
            (.patient, "check the logs", 1_024, complete),
        ] {
            let rig = Rig(pace: pace)
            await rig.start()
            rig.speak(prefix)
            rig.recognizer.emit(.endOfUtterance)
            rig.quiet(pause)
            await rig.drain()
            precondition(rig.recognizer.finishes == 0 && rig.chat.sends.isEmpty && rig.chat.steers.isEmpty,
                         "premature final during a \(pause) ms pause after \(prefix)")
            rig.recognizer.emit(.speechStarted)
            rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
            rig.recognizer.emit(.partial(full))
            rig.recognizer.willHear(full)
            rig.quiet(pace.holdMs(for: .complete) - 1)
            precondition(rig.recognizer.finishes == 0, "the old hint cannot end the continuation")
            rig.quiet(1)
            await rig.drain()
            let expected = full.prefix(1).uppercased() + full.dropFirst() + "."
            precondition(rig.recognizer.finishes == 1 && rig.chat.sends.map(\.text) == [expected]
                         && rig.chat.steers.isEmpty, "\(pause) ms: \(rig.chat.sends), \(rig.chat.steers)")
            rig.session.end()
            await rig.drain()
            precondition(rig.report["eou_sends"] as? Int == 0 && rig.report["eou_resumed"] as? Int == 0)
        }
    }

    /// The recognizer's own end-of-utterance ends the turn sooner than the hold, but only with complete words and
    /// the pace's floor of silence. The words are as the recognizer gives them: lower case, no punctuation.
    @MainActor static func endOfUtteranceAssist() async {
        let rig = Rig()
        await rig.start()
        rig.speak("what time is it in tokyo")
        rig.quiet(256)
        precondition(rig.session.silenceHold?.deadlineMs == rig.clock.nowMs + 844, "the hold alone: 1100 ms")
        rig.recognizer.emit(.endOfUtterance)
        precondition(rig.session.silenceHold?.deadlineMs == rig.clock.nowMs + 694, "the bar now drains to the 950 ms floor")
        rig.quiet(693)
        precondition(rig.recognizer.finishes == 0, "949 ms of silence is under the Natural floor")
        rig.quiet(1)
        precondition(rig.recognizer.finishes == 1, "complete words, the signal and 950 ms of silence end the turn")
        precondition(rig.session.silenceHold == nil)
        await rig.drain()
        precondition(rig.chat.sends.count == 1 && rig.chat.sends[0].text.hasPrefix("What time is it in"), "\(rig.chat.sends)")
        precondition(rig.chat.timings == [VoiceSendTiming(speechEndToSendMs: 950, holdMs: 1_100)],
                     "the send says it went 950 ms after his last word, against a 1100 ms hold: \(rig.chat.timings)")
        rig.quiet(1_100)
        precondition(rig.recognizer.finishes == 1, "the old hold doesn't also send")

        // Trailing words: the signal ends nothing, the 2200 ms trailing hold does.
        let trailing = Rig()
        await trailing.start()
        trailing.speak("check the logs and")
        trailing.quiet(256)
        trailing.recognizer.emit(.endOfUtterance)
        precondition(trailing.session.silenceHold?.deadlineMs == trailing.clock.nowMs + 1_944, "the bar keeps the trailing hold")
        trailing.quiet(1_943)
        precondition(trailing.recognizer.finishes == 0 && trailing.chat.sends.isEmpty, "a trailing \"and\" is never cut by the model")
        trailing.quiet(1)
        precondition(trailing.recognizer.finishes == 1)
        await trailing.drain()
        precondition(trailing.chat.timings == [VoiceSendTiming(speechEndToSendMs: 2_200, holdMs: 2_200)], "\(trailing.chat.timings)")

        // Speech resuming after the signal takes it back: one message, after the full hold from the new words.
        let resumed = Rig()
        await resumed.start()
        resumed.speak("check the logs")
        resumed.quiet(256)
        resumed.recognizer.emit(.endOfUtterance)
        resumed.recognizer.emit(.speechStarted)
        precondition(resumed.session.tracker.endOfUtteranceMs == nil && resumed.session.silenceHold == nil,
                     "a new voiced frame clears the signal and the drain")
        resumed.recognizer.emit(.partial("check the logs for today"))
        resumed.recognizer.willHear("check the logs for today")
        resumed.quiet(1_099)
        precondition(resumed.recognizer.finishes == 0 && resumed.chat.sends.isEmpty, "the full hold runs again")
        resumed.quiet(1)
        await resumed.drain()
        precondition(resumed.recognizer.finishes == 1 && resumed.chat.sends.map(\.text) == ["Check the logs for today."])
        precondition(resumed.chat.timings == [VoiceSendTiming(speechEndToSendMs: 1_100, holdMs: 1_100)], "\(resumed.chat.timings)")

        // Each pace ends exactly at its own floor, never a millisecond earlier.
        for pace in VoiceReplyPace.allCases {
            let paced = Rig(pace: pace)
            await paced.start()
            paced.speak("what time is it in tokyo")
            paced.recognizer.emit(.endOfUtterance)
            paced.quiet(pace.endOfUtteranceFloorMs - 1)
            precondition(paced.recognizer.finishes == 0, "\(pace): one millisecond short of the floor")
            paced.quiet(1)
            precondition(paced.recognizer.finishes == 1, "\(pace): ends at its floor")
            await paced.drain()
            precondition(paced.chat.timings == [VoiceSendTiming(speechEndToSendMs: pace.endOfUtteranceFloorMs,
                                                                holdMs: pace.holdMs(for: .complete))], "\(pace)")
            paced.session.end()
            await paced.drain()
        }
        // Trailing words can keep a signal pending even at the floor. Speech still clears it, but that is not
        // an eou_cancelled: that counter is only for resuming before the floor.
        let atFloor = Rig()
        await atFloor.start()
        atFloor.speak("check the logs and")
        atFloor.quiet(256)
        atFloor.recognizer.emit(.endOfUtterance)
        atFloor.quiet(694)
        precondition(atFloor.session.tracker.endOfUtteranceMs != nil && atFloor.recognizer.finishes == 0)
        atFloor.recognizer.emit(.activity(voiced: true, durationMs: 256))
        precondition(atFloor.session.tracker.endOfUtteranceMs == nil)

        for done in [rig, trailing, resumed, atFloor] {
            done.session.end()
            await done.drain()
        }
        func counts(_ rig: Rig) -> [Int?] { ["eou_signals", "eou_sends", "eou_cancelled", "eou_resumed"].map { rig.report[$0] as? Int } }
        precondition(counts(rig) == [1, 1, 0, 0], "ended by the rule: \(counts(rig))")
        precondition(counts(trailing) == [1, 0, 0, 0], "held back by the words, ended by the hold: \(counts(trailing))")
        precondition(counts(resumed) == [1, 0, 1, 0], "he resumed before the floor: \(counts(resumed))")
        precondition(counts(atFloor) == [1, 0, 0, 0], "resuming at the floor is not counted: \(counts(atFloor))")
    }

    /// Words soon after a turn the rule ended, with nothing playing, are counted: the rule probably cut him off.
    @MainActor static func endOfUtteranceResumedIsCounted() async {
        func endedByTheRule() async -> Rig {
            let rig = Rig()
            await rig.start()
            rig.speak("check the logs")
            rig.recognizer.emit(.endOfUtterance)
            rig.quiet(950)
            await rig.drain()
            precondition(rig.chat.sends.map(\.text) == ["Check the logs."] && rig.session.endedEarlyAtMs != nil)
            return rig
        }
        func resumedCount(_ rig: Rig) async -> Int? {
            await rig.drain()
            rig.session.end()
            await rig.drain()
            precondition(rig.report["eou_sends"] as? Int == 1)
            return rig.report["eou_resumed"] as? Int
        }
        let cut = await endedByTheRule()
        cut.quiet(2_000)
        cut.speak("for today")
        precondition(cut.session.endedEarlyAtMs == nil, "asked once")
        // The words he went on with are not lost: the first part's turn is running, so they guide it.
        cut.quiet(2_200)
        await cut.drain()
        precondition(cut.chat.sends.count == 1 && cut.chat.steers.count == 1
                     && cut.chat.steers[0].lowercased().hasPrefix("for today"), "\(cut.chat.sends) \(cut.chat.steers)")
        let cutCount = await resumedCount(cut)
        precondition(cutCount == 1, "2 s after the early end, nothing playing")

        let later = await endedByTheRule()
        later.quiet(2_001)
        later.speak("thanks")
        let laterCount = await resumedCount(later)
        precondition(laterCount == 0, "later than 2 s is a new thought")

        let over = await endedByTheRule()
        await over.receive(segments.turnA)
        over.play("u_r1", ms: 100)
        over.speak("wait use staging")
        let overCount = await resumedCount(over)
        precondition(overCount == 0, "words over the reply are talk-over, not a cut-off")
    }

    /// With the signal ignored or absent the hold is exactly what it was; Hold to talk, the stop phrase and the
    /// 30 second cap don't move.
    @MainActor static func endOfUtteranceKeepsTheOtherPaths() async {
        // Assist off (`-HMVoiceEOU 0` in Debug): the signal changes nothing, here or on the bar.
        let off = Rig(endOfUtteranceAssist: false)
        await off.start()
        off.speak("what time is it in tokyo")
        off.quiet(256)
        off.recognizer.emit(.endOfUtterance)
        precondition(off.session.tracker.endOfUtteranceMs == nil && off.session.silenceHold?.deadlineMs == off.clock.nowMs + 844)
        off.quiet(843)
        precondition(off.recognizer.finishes == 0, "today's 1100 ms hold, to the millisecond")
        off.quiet(1)
        precondition(off.recognizer.finishes == 1)

        // A signal with no utterance open ends nothing and leaves nothing behind for the next one.
        let early = Rig()
        await early.start()
        early.recognizer.emit(.endOfUtterance)
        precondition(early.session.state == .listening && early.recognizer.finishes == 0)
        early.speak("what time is it in tokyo")
        precondition(early.session.tracker.endOfUtteranceMs == nil)
        early.quiet(1_099)
        precondition(early.recognizer.finishes == 0, "no signal in this utterance: the old hold exactly")
        early.quiet(1)
        precondition(early.recognizer.finishes == 1)

        // Hold to talk has no timer: the signal is ignored while he holds, however long the silence.
        let hold = Rig(talkMode: .holdToTalk)
        await hold.start()
        hold.session.beginTalkHold()
        hold.speak("what time is it in tokyo")
        hold.quiet(256)
        hold.recognizer.emit(.endOfUtterance)
        hold.quiet(4_000)
        precondition(hold.recognizer.finishes == 0 && hold.session.tracker.endOfUtteranceMs == nil && hold.session.silenceHold == nil,
                     "only the release ends a held turn")
        hold.session.releaseTalkHold()
        await hold.drain()
        precondition(hold.recognizer.finishes == 1 && hold.chat.sends.count == 1)
        precondition(hold.chat.timings == [VoiceSendTiming(speechEndToSendMs: 4_256, holdMs: nil)],
                     "a held turn reports no hold: \(hold.chat.timings)")

        // A bare stop phrase reads incomplete on purpose, so the signal does not cut "Stop. Actually, ..." short.
        let stop = await speakingRig()
        stop.speak("stop", frames: 1)
        stop.recognizer.emit(.endOfUtterance)
        stop.quiet(2_199)
        precondition(stop.recognizer.finishes == 1 && stop.audio.drops == 0, "the stop phrase keeps its 2200 ms hold")
        stop.quiet(1)
        await stop.drain()
        precondition(stop.recognizer.finishes == 2 && stop.audio.drops == 1 && stop.transport.calls("barge").count == 1,
                     "and then stops the reply as before")

        // The 30 second cap comes first, even with a signal that the words would not let through.
        let long = Rig(pace: .patient)
        await long.start()
        long.recognizer.emit(.speechStarted)
        for _ in 0..<117 {
            long.clock.advance(by: 256)
            long.recognizer.emit(.activity(voiced: true, durationMs: 256))
        }
        long.recognizer.emit(.partial("and so on and"))
        long.recognizer.emit(.endOfUtterance)
        precondition(long.recognizer.finishes == 0, "under 30 s")
        long.quiet(48)
        precondition(long.recognizer.finishes == 1, "30 s at most")
        for done in [off, early, hold, stop, long] {
            await done.drain()
            done.session.end()
            await done.drain()
        }
        precondition(off.chat.timings == [VoiceSendTiming(speechEndToSendMs: 1_100, holdMs: 1_100)], "\(off.chat.timings)")
        for (name, rig) in [("off", off), ("early", early), ("hold", hold), ("stop", stop), ("long", long)] {
            precondition(rig.report["eou_sends"] as? Int == 0 && rig.report["eou_cancelled"] as? Int == 0, "\(name): \(rig.report)")
        }
        precondition(off.report["eou_signals"] as? Int == 0 && early.report["eou_signals"] as? Int == 0
                     && hold.report["eou_signals"] as? Int == 0, "a signal that is ignored is not counted")
    }

    @MainActor static func sendNow() async {
        let rig = Rig(pace: .patient)
        await rig.start()
        rig.session.sendNow()
        precondition(rig.recognizer.finishes == 0)
        rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        rig.session.sendNow()
        await rig.drain()
        precondition(rig.recognizer.finishes == 1 && rig.chat.sends.isEmpty, "no words means no send")
        rig.speak("check the logs and", frames: 1)
        rig.recognizer.emit(.endOfUtterance)  // A pending hint must not interfere with Send now.
        rig.recognizer.willHear("")  // An empty final must not discard the visible partial on a manual send.
        rig.session.sendNow()
        rig.session.sendNow()
        await rig.drain()
        precondition(rig.recognizer.finishes == 2 && rig.chat.sends.map(\.text) == ["Check the logs and."], "send now uses words so far")
        rig.quiet(3_500)
        precondition(rig.recognizer.finishes == 2, "the old hold doesn’t also send")
        rig.session.end()
        await rig.drain()
    }

    @MainActor static func touchStopsOnlySpeech() async {
        let rig = await speakingRig()
        rig.session.stopReplyAndListen()
        precondition(rig.session.state == .listening && rig.audio.queuedBytes == 0)
        await rig.drain()
        precondition(rig.audio.drops == 1 && rig.transport.calls("barge").count == 1)
        precondition(rig.chat.runningTurnID == "turn_a" && rig.chat.stops == 0, "touch only stops speech")
        await rig.say("check the staging logs")
        precondition(rig.chat.steers == ["Check the staging logs."], "the microphone still hears a follow-up")
        rig.session.end()
        await rig.drain()
    }

    @MainActor static func holdToTalk() async {
        let rig = Rig(talkMode: .holdToTalk)
        await rig.start()
        precondition(rig.audio.onSamples == nil)
        await rig.say("check the logs")
        precondition(rig.chat.sends.isEmpty && rig.recognizer.finishes == 0, "closed mic hears nothing")

        rig.session.beginTalkHold()
        rig.clock.advance(by: 249)
        rig.session.releaseTalkHold()
        await rig.drain()
        precondition(rig.chat.sends.isEmpty && rig.audio.onSamples == nil, "empty short hold sends nothing")

        rig.session.toggleTalkHold()  // The VoiceOver button's default action.
        guard let oldSink = rig.audio.onSamples else { preconditionFailure("hold opens the mic") }
        rig.speak("check the logs")
        rig.quiet(4_000)
        precondition(rig.chat.sends.isEmpty && rig.session.silenceHold == nil && rig.session.isHoldingToTalk,
                     "no endpoint while held, even across a long silence")
        rig.session.toggleTalkHold()
        await rig.drain()
        precondition(rig.audio.onSamples == nil && rig.chat.sends.map(\.text) == ["Check the logs."])
        oldSink([0.5, 0.5])
        precondition(rig.session.levelMeter.take() == nil, "a stale tap callback can't feed after release")

        await rig.receive(segments.turnA)
        rig.play("u_r1")
        rig.speak("this sounds like the user")
        precondition(rig.session.gate.candidateAtMs == nil && rig.audio.drops == 0, "no talk-over gate in Hold to talk")
        rig.session.beginTalkHold()
        await rig.drain()
        precondition(rig.audio.drops == 1 && rig.audio.onSamples != nil && rig.transport.calls("barge").count == 1)
        rig.speak("this is cancelled")
        rig.session.appEnteredBackground()
        rig.session.releaseTalkHold()  // Late touch-up must not send a cancelled press.
        await rig.drain()
        precondition(rig.audio.onSamples == nil && rig.chat.steers.isEmpty && rig.chat.stops == 0)
        rig.session.end()
        await rig.drain()
    }

    /// Playback is paced by the PCM it is given (24 kHz s16le: the ack is 300 ms, the reply 640 ms). Each piece's caption
    /// is a state of its own, in order, however late the main actor looks: here it looks once, 2 s later.
    @MainActor static func slowMainActorKeepsEveryCaption() async {
        let transport = FakeTransport(), recognizer = ScriptedVoiceRecognizer(), clock = ManualClock(), chat = FakeChat()
        let audio = DemoVoiceAudio(clock: clock, speed: 1)
        let session = VoiceSession(chat: chat, dependencies: VoiceSessionDependencies(
            transport: transport, audio: audio, recognizer: recognizer, clock: clock,
            textPass: { $0 }, appIsActive: { true }, requestMicrophone: { true }))
        var seen: [VoiceState] = []
        session.onTransition = { state in if seen.last != state { seen.append(state) } }
        await session.start()
        for _ in 0..<40 { await Task.yield() }
        transport.stream?.yield(segments.turnA)
        for _ in 0..<40 { await Task.yield() }
        clock.advance(by: 150)
        precondition(session.state == .speaking(caption: "Checking that now.", utteranceID: "u_ack1"), "the ack's caption is up while it plays: \(session.state)")
        clock.advance(by: 300)
        precondition(session.state == .speaking(caption: "I found it. It’s in the scroll handler — café test.", utteranceID: "u_r1"),
                     "the reply's caption is up while it plays: \(session.state)")
        clock.advance(by: 600)
        precondition(session.state == .listening, "and goes when its audio has finished: \(session.state)")

        // The same exchange again with one late look: no caption is skipped, and none is replaced early.
        seen = []
        transport.stream?.yield(segments.turnA)
        for _ in 0..<40 { await Task.yield() }
        clock.stall(by: 2_000)
        let captions = seen.compactMap { state -> String? in if case .speaking(_, let id) = state { return id } else { return nil } }
        precondition(captions == ["u_ack1", "u_r1"], "both captions shown in order after a late look: \(seen)")
        precondition(seen.last == .listening, "then listening: \(seen)")
        session.end()
        await session.settle()
    }
}
