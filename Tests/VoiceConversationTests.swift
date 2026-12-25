import Foundation

// Parts B, D and E of a conversation from Standby (docs/voice/STANDBY.md, section 8): the "I heard you" sound, how it
// ends by itself, and a turn that needs him. The fakes and `Rig` are in VoiceFakes.swift.

@main @MainActor
struct VoiceConversationTests {
    static let turnA = VoiceDemoStream.segments.turnA

    static func main() async {
        earconSound()
        await earconHoldsTheRecognizer()
        await earconCutShort()
        await handsFreeWhateverHisSetting()
        await nobodySpeaks()
        await noiseIsNotSpeech()
        await hisWordsAreStillWaiting()
        await hisFirstWordsInTheSameBlock()
        await hisQuestionDoesNotWaitForTheRest()
        await oldTalkBehindAReply()
        await silenceAfterAReply()
        await aReplyStillOnItsWay()
        await aReplyWithoutSound()
        await aReplyThatIsOnlyLate()
        await noSoundIsOwed()
        await hisWordsBeforeTheNotes()
        await goodbye()
        await failures()
        await hisEndButton()
        await interrupted()
        await aTurnThatTakesForever()
        await talkNearALongJob()
        await hisWordsKeepTheMicrophoneOpen()
        await listeningGoesOnAfterTheReply()
        await aTurnAlreadyRunning()
        await otherSessionsNeverEndThemselves()
        await aTurnThatNeedsHim()
        await theLineThatNeverCame()
        await alreadyWaitingForHim()
        print("VoiceConversation: ok (29 scenarios)")
    }

    static func waitFor(_ what: String, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        precondition(condition(), what)
    }

    static func started(earcon: Bool = false) async -> Rig {
        let rig = Rig.conversation(earcon: earcon)
        await rig.start()
        rig.quiet(512)  // the end of the phrase
        return rig
    }

    /// How it ended, after checking that the player and the Mac's voice session were let go.
    static func result(_ rig: Rig, line: UInt = #line) async -> StandbyConversationResult {
        await rig.drain()
        precondition(!rig.session.state.isActive, "it is over: \(rig.session.state)", line: line)
        precondition(!rig.audio.isRunning && rig.audio.stops == 1)
        return rig.session.conversationResult!
    }

    /// One spoken sentence of a turn, and the end of that turn's speech.
    static func reply(turn: String, utterance: String, ends: Bool = true) -> Data {
        let start = #"{"type":"sentence_start","index":0,"utterance_id":"\#(utterance)","turn_id":"\#(turn)","kind":"reply","spoken":"It is nine in the morning."}"#
        let end = VoiceDemoStream.frame(type: 1, payload: Data(#"{"type":"turn_end","turn_id":"\#(turn)"}"#.utf8))
        return VoiceDemoStream.frame(type: 1, payload: Data(start.utf8)) + VoiceDemoStream.frame(type: 2, payload: Data(count: 9_600)) + (ends ? end : Data())
    }

    /// A question and its whole reply, played to the end.
    static func exchange(_ rig: Rig, _ words: String) async {
        let turn = "turn_\(rig.chat.sends.count + 1)"
        rig.chat.nextTurn = turn
        await rig.say(words)
        precondition(rig.session.state == .waiting, "\(rig.session.state)")
        await rig.receive(reply(turn: turn, utterance: "u_" + turn))
        rig.play("u_" + turn, ms: 200)
        precondition(rig.session.state.isSpeaking)
        rig.chat.runningTurnID = nil
        rig.play(nil)
        precondition(rig.session.state == .listening)
    }

    // MARK: the "I heard you" sound

    static func earconSound() {
        checkSound(VoiceEarcon.pcm, ms: VoiceEarcon.durationMs, hz: (659, 988))
        // "I heard you, but I can't" is the same two notes the other way round: down, where the first goes up.
        checkSound(VoiceEarcon.cannotPCM, ms: VoiceEarcon.cannotMs, hz: (988, 659))
    }

    static func checkSound(_ pcm: Data, ms: Int, hz: (Double, Double)) {
        let samples = pcm.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { Double(Int16(littleEndian: $0)) / 32_768 } }
        precondition(samples.count == ms * 24 && (150...400).contains(ms))
        let peak = samples.map(abs).max()!
        precondition(peak > 0.05 && peak < 0.15, "quiet: \(peak)")
        precondition(abs(samples.first!) < 0.001 && abs(samples.last!) < 0.001, "no click at either end")
        // Two notes: the zero crossings of the first part and the last part give their pitch.
        func pitch(_ part: ArraySlice<Double>) -> Double {
            let crossings = zip(part, part.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
            return Double(crossings) * 24_000 / Double(part.count)
        }
        let first = pitch(samples[0..<2_000]), second = pitch(samples[(samples.count - 3_000)...])
        precondition(abs(first - hz.0) < 30 && abs(second - hz.1) < 30, "\(first) then \(second) Hz")
    }

    static func earconHoldsTheRecognizer() async {
        let rig = Rig.conversation(earcon: true)
        let said = (0..<4_800).map(Float.init)
        rig.input?.yield(Array(said[0..<3_200]))
        let starting = Task { await rig.session.start() }
        await waitFor("everything else is ready") { rig.transport.calls("create").count == 1 }
        precondition(rig.bell.begun == ["earcon"] && rig.bell.queuedBytes == VoiceEarcon.pcm.count && rig.bell.starts == 1)
        // He is already talking over the sound.
        rig.input?.yield(Array(said[3_200...]))
        for _ in 0..<10 {
            rig.clock.advance(by: 20)
            try? await Task.sleep(for: .milliseconds(1))
            precondition(!rig.recognizer.started && rig.ears.samples.isEmpty, "held back while the sound plays")
            guard case .preparing = rig.session.state else { preconditionFailure("\(rig.session.state)") }
        }
        rig.bell.finishPlaying()
        await waitFor("listening") { rig.clock.advance(by: 20); return rig.session.state == .listening }
        await starting.value
        await waitFor("all he said") { rig.ears.samples.count == 4_800 }
        precondition(rig.ears.samples == said, "from the first sample, also what he said over the sound")
        precondition(rig.audio.starts == 1 && rig.audio.given.isEmpty, "its own player is for the replies: no second sound")
        precondition(rig.bell.stops == 1 && !rig.bell.isRunning, "the sound's player is gone")
        rig.session.end()
        _ = await result(rig)

        // A player that never says it is done does not hold him up for long.
        let stuck = Rig.conversation(earcon: true)
        let going = Task { await stuck.session.start() }
        await waitFor("ready") { stuck.transport.calls("create").count == 1 }
        let from = stuck.clock.nowMs
        await waitFor("it listens anyway") { stuck.clock.advance(by: 20); return stuck.session.state == .listening }
        await going.value
        precondition(stuck.clock.nowMs - from <= VoiceEarcon.durationMs + 1_100)
        stuck.session.end()

        let silent = Rig.conversation(earcon: false)
        await silent.start()
        precondition(silent.audio.begun.isEmpty && silent.audio.queuedBytes == 0 && silent.bell.starts == 0, "his setting: no sound")
        silent.session.end()
    }

    static func earconCutShort() async {
        // End while the sound plays: nothing is left behind, on the phone or on the Mac.
        let rig = Rig.conversation(earcon: true)
        let starting = Task { await rig.session.start() }
        await waitFor("ready") { rig.transport.calls("create").count == 1 }
        rig.session.end()
        rig.clock.advance(by: 40)
        await starting.value
        let ended = rig.session.conversationResult!
        await rig.drain()
        precondition(!rig.session.state.isActive && ended.why == .user && !ended.sent)
        precondition(rig.transport.calls("delete").count == 1 && rig.ears.samples.isEmpty)
        precondition(rig.transport.calls("audio").isEmpty && !rig.recognizer.started)
        precondition(!rig.bell.isRunning && rig.audio.starts == 0, "no sound goes on, and no other player began")

        // No player at all.
        let mute = Rig.conversation(earcon: true)
        mute.audio.startError = CocoaError(.featureUnsupported)
        mute.bell.finishPlaying()
        await mute.start()
        precondition(mute.session.conversationResult?.why == .error && mute.transport.calls("delete").count == 1)
    }

    // MARK: how it ends

    static func handsFreeWhateverHisSetting() async {
        let rig = await started()
        precondition(rig.talkMode == .holdToTalk && rig.session.talkMode == .handsFree && !rig.session.canStartTalkHold)
        await rig.say("what time is it in Tokyo")
        precondition(rig.chat.sends.count == 1, "no button")
        rig.session.end()
    }

    static func nobodySpeaks() async {
        let rig = Rig.conversation()
        await rig.start()
        rig.quiet(5_900)
        precondition(rig.session.state == .listening)
        rig.quiet(100)
        let ended = await result(rig)
        precondition(ended == StandbyConversationResult(why: .noSpeech, sent: false, turns: 0, seconds: 6), "\(ended)")
        precondition(rig.chat.sends.isEmpty && rig.transport.calls("delete").count == 1 && rig.session.notice == nil)
    }

    static func noiseIsNotSpeech() async {
        // A cough at four seconds: voice, and no words. It does not buy another six seconds.
        let rig = await started()
        rig.quiet(3_500)
        rig.recognizer.emit(.speechStarted)
        rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        rig.quiet(3_000)
        precondition(rig.recognizer.finishes == 1)
        let cough = await result(rig)
        precondition(cough.why == .noSpeech && !cough.sent && cough.seconds < 7.1, "\(cough)")

        // He starts just in time and is not cut off.
        let late = await started()
        late.quiet(5_300)
        late.speak("check the logs for today", frames: 6)
        precondition(late.clock.nowMs > 7_000 && late.session.state.isActive)
        late.quiet(1_280)
        await late.drain()
        precondition(late.chat.sends.count == 1)
        late.session.end()
    }

    /// The models took long to load. What he said meanwhile waits, and when six seconds of listening are over the
    /// recognizer is still working through it.
    static func hisWordsAreStillWaiting() async {
        /// Twenty seconds waited. It hears them twice as fast as they were said, for `ms` on the clock.
        func behind(for ms: Int) async -> Rig {
            let rig = Rig.conversation()
            rig.input?.yield([Float](repeating: 0, count: 20 * 16_000))
            await rig.start()
            await waitFor("all of it was handed over") { rig.conversation!.audio.takenSamples == 20 * 16_000 }
            for _ in 0..<(ms / 256) {
                rig.clock.advance(by: 256)
                rig.recognizer.emit(.activity(voiced: false, durationMs: 512))
            }
            return rig
        }
        let rig = await behind(for: 7_680)
        precondition(rig.session.state == .listening, "it has heard 15 of the 20 seconds: \(rig.session.state)")
        await rig.say("check the logs for today")
        precondition(rig.chat.sends.count == 1, "what he said in the 16th is not thrown away")
        rig.session.end()

        // He said nothing in all of it: over as soon as that is known.
        let silent = await behind(for: 9_472)
        precondition(silent.session.state == .listening)
        silent.quiet(1_100)
        let ended = await result(silent)
        precondition(ended.why == .noSpeech && !ended.sent && ended.seconds < 11, "\(ended)")

        // A recognizer that stopped reporting will not catch up any more. Standby must listen again all the same.
        let stuck = await behind(for: 2_560)
        stuck.clock.advance(by: 9_000)
        precondition(stuck.session.state == .listening)
        stuck.clock.advance(by: 2_000)
        let over = await result(stuck)
        precondition(over.why == .noSpeech && !over.sent)
    }

    /// What waited until the session was ready, in blocks of so many milliseconds. The recognizer hears it twice as fast as
    /// it was said, until his first message goes out. That message, and how much was heard by then.
    static func firstMessage(blocks: [Int], said: [(from: Int, to: Int, text: String)]) async -> (text: String, heard: Int) {
        let recognizer = QueuedRecognizer(said: said)
        let rig = Rig.conversation(recognizer: recognizer)
        for ms in blocks { rig.input?.yield([Float](repeating: 0, count: ms * 16)) }
        await rig.start()
        await waitFor("all of it was handed over") { rig.conversation!.audio.readSamples == blocks.reduce(0, +) * 16 }
        while rig.chat.sends.isEmpty, recognizer.work(ms: 256) {
            rig.clock.advance(by: 128)
            await rig.drain()
        }
        await rig.drain()
        defer { rig.session.end() }
        return (VoiceIntent.normalize(rig.chat.sends.first?.text ?? "nothing"), recognizer.heard)
    }

    /// His question at the beginning of what waited, and what he said to somebody else after it. The question goes out once
    /// the recognizer has heard its end. It does not wait for the rest of the audio, and the rest is not in it.
    static func hisQuestionDoesNotWaitForTheRest() async {
        let sent = await firstMessage(blocks: [15_000], said: [(0, 200, "prometheus"), (300, 2_300, "what time is it in Tokyo"),
                                                                 (8_000, 10_000, "are you coming to dinner")])
        precondition(sent.text == "what time is it in tokyo", "his question alone: \(sent)")
        precondition(sent.heard < 5_000, "his question ended at 2300 ms, and it went out after \(sent.heard)")
    }

    /// The wake came late, so the end of the phrase, his pause and his first words are one block. None of them is lost.
    static func hisFirstWordsInTheSameBlock() async {
        let sent = await firstMessage(blocks: [1_800] + Array(repeating: 100, count: 40),
                                      said: [(0, 200, "prometheus"), (1_000, 3_000, "how many bones are in the human hand")])
        precondition(sent.text == "how many bones are in the human hand", "\(sent)")
    }

    /// 44 seconds waited when the session was ready: his question, and after it talk with somebody else. The question is
    /// answered. What was recorded before the answer was over is old by then, and nobody hears it any more: it becomes no
    /// message, and it does not keep the conversation open.
    static func oldTalkBehindAReply() async {
        for goesOn in [false, true] {
            let recognizer = QueuedRecognizer(said: [(0, 200, "prometheus"), (300, 2_300, "what time is it in Tokyo"),
                                                     (24_000, 26_000, "are you coming to dinner"), (40_000, 42_000, "bring the walnuts")])
            let rig = Rig.conversation(recognizer: recognizer)
            var recorded = 0
            func record(_ ms: Int) async {
                recorded += ms * 16
                rig.input?.yield([Float](repeating: 0, count: ms * 16))
                await waitFor("it was read") { rig.conversation!.audio.readSamples == recorded || !rig.session.state.isActive }
            }
            /// The microphone goes on, and the recognizer hears twice as fast as he talks.
            func pass(_ ms: Int) async {
                for _ in 0..<(ms / 128) where rig.session.state.isActive {
                    rig.clock.advance(by: 128)
                    await record(128)
                    _ = recognizer.work(ms: 256)
                    await rig.drain()
                }
            }
            rig.input?.yield([Float](repeating: 0, count: 44_000 * 16))
            recorded = 44_000 * 16
            await rig.start()
            await waitFor("all of it was handed over") { rig.conversation!.audio.readSamples == recorded }
            for _ in 0..<40 where rig.chat.sends.isEmpty { await pass(128) }
            precondition(rig.chat.sends.count == 1 && recognizer.waiting > 35_000, "the question is out, and the rest waits")

            await pass(1_024)
            await rig.receive(reply(turn: "turn_a", utterance: "u_a"))
            rig.play("u_a", ms: 200)
            await pass(3_072)
            precondition(rig.session.state.isSpeaking)
            rig.chat.runningTurnID = nil
            rig.play(nil)
            let from = rig.clock.nowMs
            precondition(rig.session.state == .listening)
            if goesOn {
                // Now he asks something else. That is live, and it is all that is heard.
                await pass(1_024)
                recognizer.willBeSaid("and in Paris", ms: 1_200)
                for _ in 0..<40 where rig.chat.sends.count == 1 { await pass(128) }
                precondition(VoiceIntent.normalize(rig.chat.sends.last!.text) == "and in paris" && rig.chat.sends.count == 2,
                             "\(rig.chat.sends.map(\.text))")
                precondition(rig.clock.nowMs - from < 5_000, "at once: \(rig.clock.nowMs - from)")
                rig.session.end()
                continue
            }
            for _ in 0..<400 where rig.session.state.isActive { await pass(128) }
            let ended = await result(rig)
            precondition(rig.chat.sends.count == 1 && rig.chat.steers.isEmpty,
                         "old talk became a message: \(rig.chat.sends.map(\.text) + rig.chat.steers)")
            precondition(ended.why == .silence && ended.turns == 1, "\(ended)")
            precondition((8_000...8_600).contains(rig.clock.nowMs - from), "eight seconds after the reply: \(rig.clock.nowMs - from)")
        }
    }

    static func silenceAfterAReply() async {
        let rig = await started()
        await exchange(rig, "what time is it in Tokyo")
        rig.quiet(7_800)
        precondition(rig.session.state == .listening, "he has eight seconds")
        await exchange(rig, "and in Paris?")
        let from = rig.clock.nowMs
        rig.quiet(7_800)
        precondition(rig.session.state == .listening, "eight new ones")
        rig.quiet(300)
        let ended = await result(rig)
        precondition(ended.why == .silence && ended.sent && ended.turns == 2, "\(ended)")
        precondition(rig.clock.nowMs - from <= 8_100 && abs(ended.seconds - Double(rig.clock.nowMs) / 1_000) < 0.3)
    }

    /// The turn is over in the chat, but the Mac is still making the sound of it.
    static func aReplyStillOnItsWay() async {
        let rig = await started()
        await rig.say("what time is it in Tokyo")
        rig.chat.runningTurnID = nil
        rig.quiet(12_000)
        precondition(rig.session.state.isActive, "no end was announced yet")
        await rig.receive(turnA)
        rig.play("u_r1")
        rig.clock.advance(by: 9_000)
        precondition(rig.session.state.isSpeaking)
        rig.play(nil)
        rig.quiet(7_800)
        precondition(rig.session.state.isActive)
        rig.quiet(300)
        let ended = await result(rig)
        precondition(ended.why == .silence && ended.turns == 1)

        // The end never comes (the stream dropped): it is over all the same.
        let lost = await started()
        await lost.say("what time is it in Tokyo")
        lost.chat.runningTurnID = nil
        lost.quiet(22_500)
        precondition(lost.session.state.isActive)
        lost.quiet(1_000)
        let over = await result(lost)
        precondition(over.why == .silence)
    }

    // MARK: a reply the Mac cannot say

    static func turnEnd(_ turn: String) -> Data {
        VoiceDemoStream.frame(type: 1, payload: Data(#"{"type":"turn_end","turn_id":"\#(turn)"}"#.utf8))
    }

    /// A line about a tool that takes long, with its sound.
    static func progress(turn: String) -> Data {
        let start = #"{"type":"sentence_start","index":0,"utterance_id":"u_tool","turn_id":"\#(turn)","kind":"progress","spoken":"Still looking."}"#
        return VoiceDemoStream.frame(type: 1, payload: Data(start.utf8)) + VoiceDemoStream.frame(type: 2, payload: Data(count: 4_800))
    }

    /// The Mac has ended a turn whose reply has words, and no sound of it came. It is over in that moment, not after eight
    /// seconds of silence, and the turn goes on in the chat.
    static func aReplyWithoutSound() async {
        let rig = await started()
        await rig.say("what time is it in Tokyo")
        rig.quiet(1_000)
        rig.chat.replyHasText = true
        let from = rig.clock.nowMs
        await rig.receive(turnEnd("turn_a"))
        let ended = await result(rig)
        precondition(ended.why == .noAudio && ended.sent && ended.turns == 1 && rig.clock.nowMs == from, "at once: \(ended)")
        precondition(rig.chat.stops == 0 && rig.chat.runningTurnID == "turn_a" && rig.session.notice == nil)
        precondition(rig.transport.calls("delete").count == 1 && rig.transport.calls("say").isEmpty && rig.transport.calls("barge").isEmpty)

        // The words come by another connection. Here they are the later of the two.
        let words = await started()
        await words.say("what time is it in Tokyo")
        await words.receive(turnEnd("turn_a"))
        words.clock.advance(by: 700)
        precondition(words.session.state.isActive, "no words so far: there may be nothing to say")
        words.chat.replyHasText = true
        words.clock.advance(by: 100)
        let then = await result(words)
        precondition(then.why == .noAudio, "\(then)")

        // The turn is over in the chat, and ten seconds later the Mac gives up on the sound of it. This is his second question:
        // the first was answered out loud.
        let second = await started()
        await exchange(second, "what time is it in Tokyo")
        second.chat.replyHasText = false
        second.chat.nextTurn = "turn_2"
        await second.say("and in Paris?")
        second.chat.replyHasText = true
        second.chat.runningTurnID = nil
        second.quiet(10_000)
        precondition(second.session.state.isActive, "\(second.session.state)")
        await second.receive(turnEnd("turn_2"))
        let over = await result(second)
        precondition(over.why == .noAudio && over.turns == 2, "\(over)")

        // He heard that a tool takes long. That was not the reply.
        let tool = await started()
        await tool.say("check the logs for today")
        await tool.receive(progress(turn: "turn_a"))
        tool.play("u_tool")
        tool.play(nil)
        tool.chat.replyHasText = true
        await tool.receive(turnEnd("turn_a"))
        let quiet = await result(tool)
        precondition(quiet.why == .noAudio, "\(quiet)")
    }

    /// The Mac may take ten seconds for the first sound of a reply that is complete in the chat. It says so by not ending the
    /// turn, and the reply is spoken. So is one that begins at once.
    static func aReplyThatIsOnlyLate() async {
        for wait in [0, 3_000, 10_000, 12_000] {
            let rig = await started()
            await rig.say("what time is it in Tokyo")
            rig.chat.replyHasText = true
            rig.chat.runningTurnID = nil
            rig.quiet(wait)
            precondition(rig.session.state.isActive, "after \(wait) ms: \(rig.session.state)")
            await rig.receive(reply(turn: "turn_a", utterance: "u_late"))
            rig.play("u_late", ms: 200)
            precondition(rig.session.state.isSpeaking && rig.audio.queuedBytes == 9_600)
            rig.play(nil)
            rig.quiet(7_800)
            precondition(rig.session.state == .listening, "and he can answer")
            rig.quiet(300)
            let ended = await result(rig)
            precondition(ended.why == .silence && ended.turns == 1, "\(wait): \(ended)")
        }
    }

    /// The Mac ends these turns without a sound too, and nothing is wrong.
    static func noSoundIsOwed() async {
        // It has no words: it failed, or had nothing to say.
        let empty = await started()
        await empty.say("what time is it in Tokyo")
        empty.chat.runningTurnID = nil
        await empty.receive(turnEnd("turn_a"))
        empty.quiet(7_500)
        precondition(empty.session.state == .listening)
        empty.quiet(700)
        let nothing = await result(empty)
        precondition(nothing.why == .silence, "\(nothing)")

        // He told it to be quiet before it began. The Mac answers that with the end of the turn.
        let hushed = await started()
        await hushed.say("check the logs for today")
        await hushed.say("stop")
        precondition(hushed.transport.calls("barge").count == 1)
        hushed.chat.replyHasText = true
        await hushed.receive(flushed + turnEnd("turn_a"))
        hushed.quiet(2_000)
        precondition(hushed.session.state == .listening, "\(hushed.session.state)")
        // His next question gets an answer without a sound: that one counts.
        hushed.chat.runningTurnID = nil
        hushed.chat.replyHasText = false
        hushed.chat.nextTurn = "turn_b"
        await hushed.say("what time is it in Tokyo")
        await hushed.receive(turnEnd("turn_a"))  // and once more, late
        hushed.chat.replyHasText = true
        hushed.clock.advance(by: 200)
        precondition(hushed.session.state.isActive, "that was the end of another turn")
        await hushed.receive(turnEnd("turn_b"))
        let next = await result(hushed)
        precondition(next.why == .noAudio && next.turns == 2, "\(next)")

        // A turn from before that ends just now. What it had to say was said before he woke it.
        let old = Rig.conversation()
        old.chat.runningTurnID = "turn_old"
        old.chat.replyHasText = true
        await old.start()
        await old.receive(turnEnd("turn_old"))
        old.quiet(1_000)
        precondition(old.session.state == .listening, "\(old.session.state)")
        await old.say("only the errors")
        old.clock.advance(by: 300)
        precondition(old.session.state.isActive && old.chat.steers.count == 1)
        old.session.end()

        // Started from a screen: he can read the reply there.
        let screen = Rig()
        await screen.start()
        await screen.say("what time is it in Tokyo")
        screen.chat.replyHasText = true
        await screen.receive(turnEnd("turn_a"))
        screen.quiet(20_000)
        precondition(screen.session.state == .listening)
        screen.session.end()
    }

    /// He is talking when it becomes known. He is not cut off: what he says goes out, and then it is over.
    static func hisWordsBeforeTheNotes() async {
        let rig = await started()
        await rig.say("check the logs for today")
        rig.speak("only the errors", frames: 2)
        rig.chat.replyHasText = true
        await rig.receive(turnEnd("turn_a"))
        rig.quiet(VoiceEndpointing.holdMs(for: "only the errors", pace: rig.pace) - 100)
        precondition(rig.session.state.isActive, "\(rig.session.state)")
        rig.quiet(100)
        await rig.drain()
        rig.clock.advance(by: 100)
        let ended = await result(rig)
        precondition(rig.chat.steers.count == 1 && ended.why == .noAudio && ended.turns == 2, "\(ended), \(rig.chat.steers)")
    }

    static func goodbye() async {
        let rig = await started()
        await exchange(rig, "what time is it in Tokyo")
        await rig.say("that's all")
        let ended = await result(rig)
        precondition(ended.why == .goodbye && ended.sent && ended.turns == 1)

        // Said to a silent phone, any stop phrase means "never mind": there is nothing else to stop.
        for words in ["goodbye", "never mind", "stop"] {
            let early = await started()
            await early.say(words)
            let ended = await result(early)
            precondition(ended.why == .goodbye && !ended.sent && early.chat.sends.isEmpty, "\(words): \(ended)")
        }

        // While a turn runs it stops the talking, not the conversation.
        let busy = await started()
        await busy.say("check the logs for today")
        await busy.say("stop")
        precondition(busy.session.state.isActive && busy.chat.sends.count == 1)
        busy.session.end()
    }

    static func failures() async {
        let down = Rig.conversation()
        down.transport.createError = APIError.http(503, "The speech service on the Mac is not running.")
        await down.start()
        precondition(down.session.conversationResult == StandbyConversationResult(why: .error, sent: false, turns: 0, seconds: 0))

        let offline = await started()
        offline.chat.accepts = false
        await offline.say("what time is it in Tokyo")
        let unsent = await result(offline)
        precondition(unsent.why == .error && !unsent.sent && unsent.turns == 0 && offline.session.notice != nil, "\(unsent)")

        let deaf = await started()
        await exchange(deaf, "what time is it in Tokyo")
        deaf.recognizer.emit(.failed("Speech recognition stopped."))
        let broken = await result(deaf)
        precondition(broken.why == .error && broken.sent && broken.turns == 1)

        for event in ["gone", "end"] {
            let rig = await started()
            if event == "gone" { rig.transport.stream?.finish(throwing: APIError.http(404, "")) }
            else { rig.transport.stream?.yield(VoiceDemoStream.segments.end) }
            await waitFor("the Mac closed it") { !rig.session.state.isActive }
            let ended = await result(rig)
            precondition(ended.why == .error, event)
        }
    }

    static func hisEndButton() async {
        let rig = await started()
        await rig.say("what time is it in Tokyo")
        rig.clock.advance(by: 1_000)
        rig.session.end()
        let ended = await result(rig)
        precondition(ended.why == .user && ended.sent && ended.turns == 1 && ended.seconds > 1)
        rig.session.end(why: .silence)
        precondition(rig.session.conversationResult == ended, "the first reason counts")
    }

    static func interrupted() async {
        let rig = await started()
        rig.audio.onEvent?(.interruptionBegan)
        let ended = await result(rig)
        precondition(ended.why == .interrupted && !ended.sent, "a call: it does not wait to come back")
        precondition(rig.transport.calls("delete").count == 1)
    }

    static func aTurnThatTakesForever() async {
        let rig = await started()
        await rig.say("check the logs for today")
        for _ in 0..<4 {
            rig.clock.advance(by: 240_000)
            precondition(rig.session.state == .waiting, "a word from the Mac now and then keeps it going")
            rig.play("u_status")
            rig.play(nil)
        }
        rig.clock.advance(by: 299_000)
        precondition(rig.session.state == .waiting)
        rig.clock.advance(by: 1_200)
        let ended = await result(rig)
        precondition(ended.why == .silence && ended.sent && rig.chat.stops == 0 && rig.chat.runningTurnID != nil, "the turn goes on")
    }

    // MARK: steering (section 8)

    /// What a turn that runs got from him, and whether the microphone is listened to.
    static func hears(_ rig: Rig) -> Bool { rig.conversation!.audio.sink != nil }

    /// He gave it a long job and put the phone in his pocket: 8 s after his last words, talk around it is nobody's message.
    static func talkNearALongJob() async {
        let rig = await started()
        await rig.say("check the logs for today")
        precondition(rig.session.state == .waiting && hears(rig))
        rig.quiet(8_600)
        precondition(rig.session.state == .waiting && !hears(rig), "8 s without a word: it no longer listens")
        for words in ["did you feed the cat", "stop", "goodbye"] {
            await rig.say(words)
            precondition(rig.session.state == .waiting && rig.chat.steers.isEmpty && rig.chat.sends.count == 1 && rig.chat.stops == 0, "\(words): \(rig.session.state)")
        }
        // A word from the Mac in between is not the reply.
        rig.play("u_status")
        rig.play(nil)
        precondition(!hears(rig))
        await rig.say("we should leave at six")
        precondition(rig.chat.steers.isEmpty && rig.session.state == .waiting && !hears(rig))
        // The turn is over in the chat, and the sound of its reply is on its way.
        rig.chat.runningTurnID = nil
        rig.quiet(3_000)
        await rig.say("where are the keys")
        precondition(rig.chat.steers.isEmpty && rig.chat.sends.count == 1 && !hears(rig), "still nobody's message")
        // Nothing of all that is left for the recognizer.
        await rig.receive(reply(turn: "turn_a", utterance: "u_reply"))
        rig.play("u_reply", ms: 200)
        rig.play(nil)
        precondition(rig.session.state == .listening && hears(rig), "the reply has been said: it listens as before")
        await rig.say("and yesterday?")
        precondition(rig.chat.sends.map(\.text) == ["Check the logs for today.", "And yesterday?"], "\(rig.chat.sends)")
        rig.session.end()

        // Started from a screen, nothing of this applies.
        let screen = Rig()
        await screen.start()
        await screen.say("check the logs for today")
        screen.quiet(60_000)
        await screen.say("only the errors")
        precondition(screen.chat.steers.count == 1)
        screen.session.end()
    }

    static func hisWordsKeepTheMicrophoneOpen() async {
        let rig = await started()
        await rig.say("check the logs for today")
        // Each steer gives him 8 s more, and he is never cut off in the middle of one.
        for words in ["only the errors", "and the crash reports", "from this morning on"] {
            rig.quiet(7_400)
            await rig.say(words)  // it goes on past the 8 s
        }
        precondition(rig.chat.steers.count == 3 && rig.session.state == .waiting && hears(rig), "\(rig.chat.steers)")
        // A cough is not a word.
        rig.quiet(6_000)
        rig.recognizer.emit(.speechStarted)
        rig.clock.advance(by: 256)
        rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        rig.quiet(1_500)
        await rig.drain()
        precondition(rig.chat.steers.count == 3)
        rig.quiet(1_400)
        precondition(!hears(rig))
        // 5 minutes after his last word it is over, as before.
        rig.clock.advance(by: 300_000)
        let ended = await result(rig)
        precondition(ended.why == .silence && ended.turns == 4 && rig.chat.runningTurnID != nil, "\(ended)")
    }

    static func listeningGoesOnAfterTheReply() async {
        // He presses the bar's stop button: he is there, and it listens to him.
        let rig = await started()
        await rig.say("read me the news")
        rig.quiet(8_600)
        await rig.receive(reply(turn: "turn_a", utterance: "u_1", ends: false))
        rig.play("u_1")
        precondition(!hears(rig))
        rig.session.stopReplyAndListen()
        precondition(hears(rig))
        await rig.say("only the weather")
        precondition(rig.chat.steers.count == 1)
        rig.quiet(8_600)
        precondition(!hears(rig), "and 8 s later no more")
        // His own switch still counts: he turned the microphone off meanwhile, so the end of the reply does not open it.
        rig.session.setMicMuted(true)
        rig.chat.runningTurnID = nil
        await rig.receive(reply(turn: "turn_a", utterance: "u_2"))
        rig.play("u_2")
        rig.play(nil)
        precondition(rig.session.state == .listening && !hears(rig))
        rig.session.setMicMuted(false)
        precondition(hears(rig))
        rig.session.end()

        // The turn ends without a word from the Mac. It listens again all the same, and then it is over by itself.
        let mute = await started()
        await mute.say("check the logs for today")
        mute.quiet(8_600)
        mute.chat.runningTurnID = nil
        mute.quiet(14_000)
        precondition(!hears(mute))
        mute.quiet(1_600)
        precondition(hears(mute) && mute.session.state == .listening)
        await mute.say("anything?")
        precondition(mute.chat.sends.count == 2)
        mute.session.end()

        // A reply in parts: 8 s after his words the microphone stays closed in the gaps too, and a short one is never missed.
        let parts = await started()
        await parts.say("tell me a story")
        parts.quiet(2_000)
        parts.play("u_1")
        parts.clock.advance(by: 7_000)
        parts.play(nil)
        precondition(!hears(parts), "the turn goes on")
        parts.session.end()
    }

    /// His chat has a job running from before. That is no reason to listen for minutes when he says nothing.
    static func aTurnAlreadyRunning() async {
        let rig = Rig.conversation()
        rig.chat.runningTurnID = "turn_old"
        await rig.start()
        rig.quiet(3_000)
        precondition(rig.session.state == .waiting && rig.transport.calls("attach").count == 1, "the rest of its reply is spoken")
        await rig.receive(reply(turn: "turn_old", utterance: "u_old"))
        rig.play("u_old")
        rig.clock.advance(by: 5_000)
        precondition(rig.session.state.isSpeaking, "he is not cut off from it")
        rig.play(nil)
        rig.quiet(5_700)
        precondition(rig.session.state.isActive)
        rig.quiet(600)
        let ended = await result(rig)
        precondition(ended.why == .noSpeech && !ended.sent && rig.chat.stops == 0, "\(ended)")

        let silent = Rig.conversation()
        silent.chat.runningTurnID = "turn_old"
        await silent.start()
        silent.quiet(6_400)
        let over = await result(silent)
        precondition(over.why == .noSpeech && over.seconds < 6.5, "\(over)")
    }

    static func otherSessionsNeverEndThemselves() async {
        let rig = Rig()
        await rig.start()
        rig.quiet(60_000)
        precondition(rig.session.state == .listening && rig.session.conversationResult == nil)
        await rig.say("stop")
        precondition(rig.session.state == .listening, "a stop phrase only stops the talking")
        rig.chat.needsPerson = true
        rig.quiet(1_000)
        precondition(rig.session.state == .listening && rig.transport.calls("say").isEmpty)
        rig.audio.onEvent?(.interruptionBegan)
        precondition(rig.session.state == .paused)
        rig.session.end()
    }

    // MARK: a turn that needs his approval, or asks him something

    static let line = "That needs your OK in the app."
    static let spokenLine = VoiceDemoStream.frame(type: 1, payload: Data(
        #"{"type":"sentence_start","index":0,"utterance_id":"u_line","kind":"notice","spoken":"That needs your OK in the app."}"#.utf8))
        + VoiceDemoStream.frame(type: 2, payload: Data(count: 9_600))
    static let flushed = VoiceDemoStream.frame(type: 1, payload: Data(#"{"type":"flushed"}"#.utf8))

    static func aTurnThatNeedsHim() async {
        let rig = await started()
        await rig.say("check the logs for today")
        // The Mac reads the question itself out loud. On a locked phone the fixed line is said instead.
        let asked = #"{"type":"sentence_start","index":0,"utterance_id":"u_ask","turn_id":"turn_a","kind":"prompt","spoken":"Hermes wants approval to delete the logs; you can answer on screen."}"#
        await rig.receive(VoiceDemoStream.frame(type: 1, payload: Data(asked.utf8)) + VoiceDemoStream.frame(type: 2, payload: Data(count: 4_800)))
        rig.play("u_ask", ms: 40)
        rig.chat.needsPerson = true
        rig.clock.advance(by: VoiceSession.tickMs)
        await rig.drain()
        precondition(rig.audio.drops >= 1 && rig.audio.queuedBytes == 0, "the Mac's own words are cut")
        let calls = rig.transport.calls.map(\.name)
        precondition(calls.firstIndex(of: "barge")! < calls.firstIndex(of: "say")!, "in this order, or the line is dropped too")
        precondition(rig.transport.calls("say").map(\.args) == [[line, "notice"]])
        // More of the question was on its way: it is not heard.
        await rig.receive(VoiceDemoStream.frame(type: 2, payload: Data(count: 4_800)))
        precondition(rig.audio.queuedBytes == 0)
        // His words are not an answer to something he has not seen.
        rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        rig.recognizer.emit(.partial("yes do it"))
        rig.recognizer.emit(.final("yes do it"))
        await rig.drain()
        precondition(rig.chat.steers.isEmpty && rig.chat.sends.count == 1 && rig.session.state.isActive)

        rig.audio.holdsQueue = true
        await rig.receive(flushed + spokenLine)
        precondition(rig.audio.queuedBytes == 9_600)
        rig.play("u_line", ms: 100)
        rig.clock.advance(by: 1_500)
        precondition(rig.session.state == .speaking(caption: line, utteranceID: "u_line"), "\(rig.session.state)")
        rig.audio.finishPlaying()
        rig.clock.advance(by: 700)
        let ended = await result(rig)
        precondition(ended.why == .silence && ended.sent && ended.turns == 1 && rig.chat.stops == 0, "the turn waits for him: \(ended)")
        precondition(rig.transport.calls("say").count == 1, "said once")
    }

    static func theLineThatNeverCame() async {
        let rig = await started()
        await rig.say("check the logs for today")
        rig.chat.needsPerson = true
        rig.clock.advance(by: 9_900)
        precondition(rig.session.state.isActive)
        rig.clock.advance(by: 300)
        let ended = await result(rig)
        precondition(ended.why == .silence && ended.sent)
    }

    /// The pinned chat was waiting for him before he said a word: he hears why nothing will happen.
    static func alreadyWaitingForHim() async {
        let rig = Rig.conversation()
        rig.chat.needsPerson = true
        rig.chat.runningTurnID = "turn_old"
        await rig.start()
        rig.clock.advance(by: VoiceSession.tickMs)
        await rig.drain()
        precondition(rig.transport.calls("say").map(\.args) == [[line, "notice"]])
        rig.clock.advance(by: 11_000)
        let ended = await result(rig)
        precondition(ended.why == .silence && !ended.sent)
    }
}
