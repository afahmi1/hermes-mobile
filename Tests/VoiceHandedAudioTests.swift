import Foundation

// Part A of a conversation from Standby (docs/voice/STANDBY.md, sections 4 and 8): the microphone audio is handed to the
// session. The fakes and `Rig` are in VoiceFakes.swift.

@main @MainActor
struct VoiceHandedAudioTests {
    static func main() async {
        planHasNoTapAndNoCall()
        await everySampleOnceInOrder()
        await closedWhileAReplyPlays()
        await theStreamEnding()
        endedBeforeAnyoneRead()
        wakePhraseSpellings()
        await phraseThenAPause()
        await phraseInTheSameBreath()
        hisFirstWordIsNeverThePhrases()
        await onlyTheFirstWords()
        await wordsSaidBeforeItWasReady()
        print("VoiceHandedAudio: ok (11 scenarios)")
    }

    static func waitFor(_ what: String, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        precondition(condition(), what)
    }

    /// `count` samples that carry their own index.
    static func numbered(_ range: Range<Int>) -> [Float] { range.map(Float.init) }

    /// The conversation was over before it could listen, so nobody ever read. Its owner can keep it until the next one, and
    /// meanwhile nothing the phone hears may wait there.
    static func endedBeforeAnyoneRead() {
        func handed() -> (VoiceHandedAudio, AsyncStream<[Float]>.Continuation) {
            let (stream, input) = AsyncStream.makeStream(of: [Float].self)
            return (VoiceHandedAudio(stream), input)
        }
        let (audio, input) = handed()
        guard case .enqueued = input.yield([1]) else { preconditionFailure("what he says at once waits for the session") }
        audio.stop()
        guard case .terminated = input.yield([2]) else { preconditionFailure("the stream is let go") }
        withExtendedLifetime(audio) {}
    }

    // MARK: the engine's plan

    static func planHasNoTapAndNoCall() {
        for borrowed in [false, true] {
            for echo in [false, true] {
                for headset in [false, true] {
                    for route in [VoiceAudioRoute.automatic, .speaker] {
                        var plan = VoiceAudioSessionPlan(borrowed: borrowed, echoCancellation: echo, headsetMicrophone: headset, route: route)
                        precondition(plan.installsTap, "every other session listens for itself")
                        plan.handedIn = true
                        precondition(!plan.installsTap && !plan.enableVoiceProcessing)
                        precondition(plan.start.isEmpty && plan.stop.isEmpty, "no session call, with or without a base hold")
                        for isDefault in [false, true] {
                            for hfp in [false, true] {
                                precondition(plan.afterGraphSetup(modeIsDefault: isDefault, hasHFP: hfp).isEmpty)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: the samples

    static func everySampleOnceInOrder() async {
        let rig = Rig.conversation()
        // Said before the session is ready, in blocks of every size a recorder may hand over.
        var next = 0
        func give(_ count: Int) { rig.input?.yield(numbered(next..<next + count)); next += count }
        for size in [3_200, 1, 1_024, 7, 4_096, 160] { give(size) }
        rig.recognizer.prepareDelayMs = 20
        rig.session.onTransition = { state in
            if case .preparing = state { precondition(rig.ears.samples.isEmpty, "nothing is read before the recognizer runs") }
        }
        await rig.session.start()
        precondition(rig.session.state == .listening && rig.recognizer.started)
        for size in [682, 683, 1, 2_048, 341] { give(size) }
        await waitFor("all of it arrived") { rig.ears.samples.count >= next }
        for _ in 0..<200 { give(341) }
        await waitFor("and what came live") { rig.ears.samples.count >= next }
        precondition(rig.ears.samples == numbered(0..<next), "none dropped, none repeated, in order")
        precondition(!rig.audio.capturesMicrophone && rig.audio.onSamples == nil && rig.audio.starts == 1, "the engine only plays")
        // The voice bar's meter reads the same samples.
        rig.input?.yield([Float](repeating: 0.3, count: 1_600))
        await waitFor("the loud block") { rig.ears.samples.count == next + 1_600 }
        rig.clock.advance(by: VoiceSession.tickMs)
        precondition(rig.session.inputLevel > 0.5, "\(rig.session.inputLevel)")
        rig.session.end()
        precondition(rig.audio.stops == 1)
    }

    /// No echo cancellation here: what the microphone hears while a reply plays is thrown away, not kept for later.
    static func closedWhileAReplyPlays() async {
        let rig = Rig.conversation()
        await rig.start()
        rig.input?.yield(numbered(0..<100))
        await waitFor("the question") { rig.ears.samples.count == 100 }
        await rig.say("where did zade put the scroll handler")
        await rig.receive(VoiceDemoStream.segments.turnA)
        rig.play("u_r1")
        precondition(rig.session.state.isSpeaking)
        rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        rig.recognizer.emit(.partial("stop"))
        precondition(rig.session.state.isSpeaking, "a late frame does not cut the reply")
        for block in 0..<20 { rig.input?.yield(numbered(1_000 + block * 10..<1_010 + block * 10)) }
        await waitFor("the reply's own sound was read") { rig.conversation?.audio.readSamples == 300 }
        precondition(rig.ears.samples == numbered(0..<100), "the recognizer never got it")
        rig.play(nil)
        rig.input?.yield(numbered(2_000..<2_050))
        await waitFor("the microphone is open again") { rig.ears.samples.count == 150 }
        precondition(Array(rig.ears.samples.suffix(50)) == numbered(2_000..<2_050), "from now on, not from the reply")
        rig.session.end()
    }

    /// Whoever records lost the microphone: there is nothing left to listen to.
    static func theStreamEnding() async {
        let rig = Rig.conversation()
        await rig.start()
        rig.input?.finish()
        await waitFor("it ended") { rig.session.state == .idle }
        precondition(rig.session.conversationResult?.why == .interrupted)
    }

    // MARK: the wake phrase stays out of the message

    /// Spellings the recognizer gave for the phrase and its end on the Mac, before the request (REPORT-b3a.md).
    static func wakePhraseSpellings() {
        func trimmed(_ heard: String, _ phrases: [String] = ["Hey Prometheus"]) -> String { VoiceWakeTail(phrases: phrases).trim(heard) }
        for (heard, left) in [
            ("what time is it in tokyo", "what time is it in tokyo"),
            ("prometheus what time is it", "what time is it"),
            ("Hey Prometheus, what time is it?", "what time is it?"),
            ("apromethus what time is it", "what time is it"),
            ("promethius is it raining", "is it raining"),
            ("pro metheus check the logs", "check the logs"),
            ("theus check the logs", "check the logs"),
            ("prometheus", ""),
            // Words of his that only look a little like it.
            ("promote the last build", "promote the last build"),
            ("use the other one", "use the other one"),
            ("us and the team need a plan", "us and the team need a plan"),
            ("hey what is new", "hey what is new"),
            ("", ""),
        ] { precondition(trimmed(heard) == left, "\(heard) -> \(trimmed(heard))") }
        precondition(trimmed("hermes is it raining", ["Hey Hermes"]) == "is it raining")
        precondition(trimmed("compute the sum", ["Hello Computer"]) == "compute the sum", "a real word one letter away stays")
        precondition(trimmed("end the conversation", ["Hello Friend"]) == "end the conversation")
        // The model's own spelling of his voice, from the enrollment.
        precondition(trimmed("for meethius what time is it", ["Hey Prometheus", "for meethius"]) == "what time is it")
        precondition(trimmed("anything at all", []) == "anything at all")
    }

    /// He says the phrase and waits for the sound. What the recognizer made of the phrase's end is not his message,
    /// whatever word it became, and it counts neither as speech nor as a turn.
    static func phraseThenAPause() async {
        for made in ["yes", "easiest", "theus", ""] {
            let rig = Rig.conversation()
            await rig.start()
            rig.recognizer.emit(.speechStarted)
            rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
            if !made.isEmpty { rig.recognizer.emit(.partial(made)) }
            rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
            precondition(rig.session.state == .listening, "the end of the phrase is not speech")
            rig.quiet(1_536)
            precondition(rig.session.state == .listening && rig.recognizer.finishes == 0)
            let before = made.isEmpty ? "" : made + " "
            rig.recognizer.emit(.speechStarted)
            rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
            rig.recognizer.emit(.partial(before + "what time is it in tokyo"))
            precondition(rig.session.state == .hearing(partial: "what time is it in tokyo"), "\(rig.session.state)")
            rig.recognizer.willHear(before + "what time is it in tokyo")
            rig.quiet(1_280)
            await rig.drain()
            precondition(rig.chat.sends.map(\.text) == ["What time is it in tokyo."], "\(rig.chat.sends)")
            rig.session.end()
        }
    }

    /// He talks straight on: no pause to go by, so the phrase goes by its spelling. The first word is there.
    static func phraseInTheSameBreath() async {
        for (heard, sent) in [("what time is it in tokyo", "What time is it in tokyo."), ("theus what time is it", "What time is it."),
                              ("prometheus is it raining outside", "Is it raining outside.")] {
            let rig = Rig.conversation()
            await rig.start()
            for frame in 0..<6 {
                rig.clock.advance(by: 256)
                rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
                if frame > 1 { rig.recognizer.emit(.partial(heard)) }
            }
            rig.recognizer.willHear(heard)
            rig.quiet(1_280)
            await rig.drain()
            precondition(rig.chat.sends.map(\.text) == [sent], "\(heard) -> \(rig.chat.sends)")
            rig.session.end()
        }
        // The phrase alone, however much of it is heard, sends nothing.
        let rig = Rig.conversation()
        await rig.start()
        for _ in 0..<4 { rig.clock.advance(by: 256); rig.recognizer.emit(.activity(voiced: true, durationMs: 256)) }
        rig.recognizer.willHear("hey prometheus")
        rig.quiet(2_560)
        await rig.drain()
        precondition(rig.recognizer.finishes == 1 && rig.chat.sends.isEmpty && rig.session.state == .listening)
        rig.session.end()
    }

    /// The recognizer can have his first words before the voice-activity frame that says he is talking, and that frame can
    /// still read as silence when he starts softly. Losing his words would be worse than keeping a stray "yes".
    static func hisFirstWordIsNeverThePhrases() {
        var tail = VoiceWakeTail(phrases: ["Hey Prometheus"])
        func hears(_ voiced: Bool, _ words: String) -> Bool { tail.frame(voiced: voiced, durationMs: 256, heard: words) }
        precondition(!hears(true, "") && !hears(false, "yes") && !hears(false, "yes"))
        precondition(!hears(false, "yes check the"), "his first frame, missed")
        precondition(hears(true, "yes check the logs"))
        precondition(tail.trim("yes check the logs for today") == "check the logs for today", tail.trim("yes check the logs for today"))
    }

    /// Only the first thing he says is trimmed. Later the name is a word like any other.
    static func onlyTheFirstWords() async {
        let rig = Rig.conversation()
        await rig.start()
        rig.quiet(512)
        await rig.say("prometheus is it raining")
        rig.chat.runningTurnID = nil
        await rig.receive(VoiceDemoStream.segments.turnA)
        rig.play(nil)
        await rig.say("prometheus is a film")
        precondition(rig.chat.sends.map(\.text) == ["Is it raining.", "Prometheus is a film."], "\(rig.chat.sends)")
        rig.session.end()
    }

    /// He said it all before the models were loaded. The recognizer works through that faster than it was said, and the
    /// pause at the end already happened: the message goes at once instead of waiting for the hold a second time. A pause
    /// inside his sentence is still only a pause.
    static func wordsSaidBeforeItWasReady() async {
        let rig = Rig.conversation()
        rig.input?.yield([Float](repeating: 0, count: 5_000 * 16))
        rig.clock.advance(by: 60_000)
        await rig.start()
        await waitFor("the five seconds") { rig.ears.samples.count == 80_000 }
        let words = "check the logs for today"
        // 0 and 1: the phrase's end. 2 to 4: "check the logs". 5 to 7: a pause. 8 to 10: "for today". Then silence.
        for frame in 0..<19 {
            let voiced = (0...4).contains(frame) || (8...10).contains(frame)
            rig.recognizer.emit(.activity(voiced: voiced, durationMs: 256))
            if frame == 4 { rig.recognizer.emit(.partial("check the logs")) }
            if frame == 10 { rig.recognizer.emit(.partial(words)); rig.recognizer.willHear(words) }
            if frame < 14 { precondition(rig.recognizer.finishes == 0, "frame \(frame): the pause was 768 ms, the hold is 1100") }
        }
        precondition(rig.recognizer.finishes == 1, "2 s of silence after his words were in the audio already")
        await rig.drain()
        precondition(rig.chat.sends.map(\.text) == ["Check the logs for today."])
        rig.session.end()
    }
}
