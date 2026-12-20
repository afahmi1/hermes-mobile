import Foundation

/// Ported cases from the Hermes desktop app's voice tests (apps/desktop/src/lib/voice-endpointing.test.ts,
/// voice-stop-word.test.ts, voice-tts-echo.test.ts, voice-barge-in.test.ts), plus the phone's own rules.
@main
struct VoiceLogicTests {
    static func main() {
        endpointing()
        intents()
        echo()
        bargeGate()
        playbackRemainder()
        playbackPrefill()
        endOfUtteranceOrder()
        endOfUtteranceRule()
        print("VoiceLogic: ok")
    }

    /// The turn ends at the earlier of the silence hold and the recognizer's end-of-utterance, which counts only
    /// when the words read complete and a floor of silence has passed since the last voiced frame.
    static func endOfUtteranceRule() {
        // What the recognizer really gives: lower case, no punctuation.
        let question = "what time is it in tokyo", trailing = "what time is it in tokyo and"
        precondition(VoiceReplyPace.allCases.map(\.endOfUtteranceFloorMs) == [250, 350, 500], "Quick, Natural, Patient")

        var tracker = VoiceEndpointTracker()
        tracker.voice(at: 1_000)
        tracker.endOfUtterance(at: 1_200)
        precondition(!tracker.hasEnded(at: 1_349, transcript: question), "the signal before the 350 ms floor ends nothing")
        precondition(tracker.hasEnded(at: 1_350, transcript: question) && tracker.endedEarly(at: 1_350, transcript: question))
        precondition(tracker.hasEnded(at: 1_400, transcript: question), "complete words and 400 ms of silence end a Natural turn")
        precondition(tracker.silenceHold(transcript: question) == VoiceSilenceHold(startMs: 1_000, deadlineMs: 1_350),
                     "the bar drains to the earlier end")
        precondition(!tracker.hasEnded(at: 3_199, transcript: trailing) && tracker.hasEnded(at: 3_200, transcript: trailing),
                     "trailing words keep their 2200 ms hold whatever the model says")
        precondition(!tracker.endedEarly(at: 3_200, transcript: trailing))
        precondition(tracker.silenceHold(transcript: trailing) == VoiceSilenceHold(startMs: 1_000, deadlineMs: 3_200))
        // What the Mac probe heard (docs/voice/app.md). The recognizer's text has no punctuation, so words read
        // complete only by how they open. A plain statement does not, and keeps its trailing hold with or without
        // the signal; so does the "and" the model heard as "in".
        for heard in ["i need to restart the gateway", "check the logs in"] {
            precondition(VoiceEndpointing.shape(heard) == .incomplete, heard)
            precondition(tracker.silenceHold(transcript: heard) == VoiceSilenceHold(startMs: 1_000, deadlineMs: 3_200), heard)
        }
        for heard in ["check the logs", "what time is it in toti"] {
            precondition(tracker.silenceHold(transcript: heard) == VoiceSilenceHold(startMs: 1_000, deadlineMs: 1_350), heard)
        }

        // Speech resuming takes the signal back: the full hold runs from the new voiced frame.
        tracker.voice(at: 1_300)
        precondition(tracker.endOfUtteranceMs == nil)
        precondition(!tracker.hasEnded(at: 2_399, transcript: question) && tracker.hasEnded(at: 2_400, transcript: question))
        precondition(!tracker.endedEarly(at: 2_400, transcript: question), "that end is the hold's")
        tracker.endOfUtterance(at: 1_400)
        tracker.reset()
        precondition(tracker.endOfUtteranceMs == nil && !tracker.isHearing, "a reset forgets the signal")

        // A signal that comes after the floor ends the turn when it comes.
        var late = VoiceEndpointTracker()
        late.voice(at: 0)
        precondition(!late.hasEnded(at: 700, transcript: question))
        late.endOfUtterance(at: 700)
        precondition(late.hasEnded(at: 700, transcript: question) && late.silenceHold(transcript: question)?.deadlineMs == 700)

        // No signal is today's hold exactly; with one, only complete words move, to the pace's floor.
        for pace in VoiceReplyPace.allCases {
            for text in [question, trailing, ""] {
                let complete = VoiceEndpointing.shape(text) == .complete
                let hold = pace.holdMs(for: complete ? .complete : .incomplete)
                var plain = VoiceEndpointTracker(pace: pace)
                plain.voice(at: 500)
                precondition(plain.silenceHold(transcript: text) == VoiceSilenceHold(startMs: 500, deadlineMs: 500 + hold))
                precondition(!plain.hasEnded(at: 499 + hold, transcript: text) && plain.hasEnded(at: 500 + hold, transcript: text))
                precondition(!plain.endedEarly(at: 500 + hold, transcript: text), "\(pace) \(text)")
                var assisted = plain
                assisted.endOfUtterance(at: 600)
                let end = 500 + (complete ? pace.endOfUtteranceFloorMs : hold)
                precondition(assisted.silenceHold(transcript: text) == VoiceSilenceHold(startMs: 500, deadlineMs: end))
                precondition(!assisted.hasEnded(at: end - 1, transcript: text) && assisted.hasEnded(at: end, transcript: text))
                precondition(assisted.endedEarly(at: end, transcript: text) == complete, "\(pace) \(text)")
            }
        }

        // Nothing to end before any voice; the 30 s cap still comes first; a fixed hold is not shortened.
        var idle = VoiceEndpointTracker()
        idle.endOfUtterance(at: 100)
        precondition(idle.endOfUtteranceMs == nil && !idle.hasEnded(at: 99_000, transcript: question))
        var long = VoiceEndpointTracker(pace: .patient)
        for ms in stride(from: 0, through: 29_900, by: 100) { long.voice(at: ms) }
        long.endOfUtterance(at: 29_950)
        precondition(long.silenceHold(transcript: question)?.deadlineMs == 30_000 && !long.endedEarly(at: 30_000, transcript: question))
        var fixed = VoiceEndpointTracker()
        fixed.fixedHoldMs = 3_000
        fixed.voice(at: 0)
        fixed.endOfUtterance(at: 100)
        precondition(!fixed.hasEnded(at: 2_999, transcript: question) && fixed.hasEnded(at: 3_000, transcript: question))
    }

    /// The model's end-of-utterance reaches the session in audio order with the 256 ms voice-activity frames.
    static func endOfUtteranceOrder() {
        var order = VoiceEouOrder()
        precondition(order.signalled(latestFrameVoiced: false) && !order.held, "after a silent frame it goes out at once")
        precondition(!order.frame(), "nothing waits")
        precondition(!order.signalled(latestFrameVoiced: true) && !order.signalled(latestFrameVoiced: true) && order.held,
                     "after a voiced frame it waits, however often the loop asks")
        precondition(order.frame(), "the next frame releases it")
        precondition(!order.frame(), "once")
        precondition(!order.signalled(latestFrameVoiced: true))
        order.reset()
        precondition(!order.frame(), "a reset forgets the waiting signal")
    }

    static func playbackPrefill() {
        var prefill = VoiceUtterancePrefill()
        prefill.receive(2_400)
        prefill.receive(3_599)
        precondition(!prefill.ready, "one frame short of 250 ms")
        prefill.receive(1)
        precondition(prefill.ready, "250 ms primes the utterance")
        prefill.receive(1)
        precondition(prefill.ready, "a refill never starts a new prefill for the same utterance")
        prefill = VoiceUtterancePrefill()
        prefill.receive(480)
        prefill.finish()
        precondition(prefill.ready, "the final chunk releases a short utterance")
    }

    static func playbackRemainder() {
        let pcm = VoiceQueuedPCM(utteranceID: "reply", offset: 480, samples: (0..<480).map { Float($0) }[...])
        let scheduled = VoiceScheduledPCM(pcm: pcm, start: 1_440)
        precondition(scheduled.remainder(at: 1_000)?.samples == pcm.samples)
        let tail = scheduled.remainder(at: 1_680)!
        precondition(tail.samples.count == 240 && tail.samples.first == 240 && tail.samples.last == 479)
        precondition(tail.position(after: 0) == .init(utteranceID: "reply", playedMs: 30))
        precondition(scheduled.remainder(at: 1_920) == nil)
        let resumed = VoiceScheduledPCM(pcm: tail, start: 0)
        precondition(resumed.remainder(at: 120)?.position(after: 0).playedMs == 35, "subsequent restart is relative to the new clock")
    }

    static func endpointing() {
        let isStop: (String) -> Bool = { $0.range(of: #"^\W*stop\W*$"#, options: [.regularExpression, .caseInsensitive]) != nil }
        for text in ["What's 17 times 23?", "Tell me the weather in Paris", "set a timer for five minutes",
                     "I think that's fine.", "Can you open the logs", "Thanks!"] {
            precondition(VoiceEndpointing.shape(text, isStopPhrase: isStop) == .complete, "complete: \(text)")
        }
        for text in ["", "   ", "I was thinking about the", "Check the logs and", "So um", "uh", "Let me think,",
                     "What I want is to", "my favourite colour is", "Stop."] {
            precondition(VoiceEndpointing.shape(text, isStopPhrase: isStop) == .incomplete, "trailing off: \(text)")
        }
        precondition(VoiceReplyPace.default == .natural)
        precondition(VoiceEndpointing.holdMs(for: "What time is it in Tokyo?") == 1_100)
        precondition(VoiceEndpointing.holdMs(for: "What time is it in Tokyo and") == 2_200)
        for (pace, complete, trailing) in [(VoiceReplyPace.quick, 600, 1_400), (.natural, 1_100, 2_200), (.patient, 1_800, 3_500)] {
            precondition(VoiceEndpointing.holdMs(for: "", pace: pace) == trailing)
            for (text, hold) in [("What time is it in Tokyo?", complete), ("What time is it in Tokyo and", trailing)] {
                var timed = VoiceEndpointTracker(pace: pace)
                timed.voice(at: 0)
                precondition(!timed.hasEnded(at: hold - 1, transcript: text))
                timed.voice(at: hold - 1)
                precondition(!timed.hasEnded(at: 2 * hold - 2, transcript: text))
                precondition(timed.hasEnded(at: 2 * hold - 1, transcript: text))
            }
        }
        precondition(VoiceEndpointing.holdMs(for: "What time is it in Tokyo?", fixedMs: 3_000) == 3_000)
        precondition(VoiceEndpointing.holdMs(for: "and", fixedMs: 3_000) == 3_000)
        precondition(VoiceEndpointing.holdMs(for: "Stop.", pace: .quick) == 1_400, "the default stop matcher holds a bare stop")

        // The tracker: nothing ends before voice; 600 ms after a finished sentence, 1400 ms after a trailing
        // one, and 30 s from the first voice whatever the words.
        var tracker = VoiceEndpointTracker(pace: .quick)
        precondition(!tracker.hasEnded(at: 99_000, transcript: "Done."), "no voice, no end")
        tracker.voice(at: 1_000)
        tracker.voice(at: 2_000)
        precondition(!tracker.hasEnded(at: 2_599, transcript: "Can you open the logs"))
        precondition(tracker.hasEnded(at: 2_600, transcript: "Can you open the logs"))
        precondition(!tracker.hasEnded(at: 3_399, transcript: "Check the logs and"))
        precondition(tracker.hasEnded(at: 3_400, transcript: "Check the logs and"))
        var long = VoiceEndpointTracker(pace: .patient)
        for ms in stride(from: 0, through: 29_900, by: 100) { long.voice(at: ms) }
        precondition(!long.hasEnded(at: 29_999, transcript: "and so on and"))
        precondition(long.hasEnded(at: 30_000, transcript: "and so on and"), "30 s cap")
        long.reset()
        precondition(!long.isHearing && !long.hasEnded(at: 90_000, transcript: ""))
    }

    static func intents() {
        for phrase in ["stop", "Stop", "STOP", "stop.", "stop!", " stop ", "stop…", "stop it", "please stop",
                       "stop please", "never mind", "nevermind", "cancel", "hermes stop", "hey hermes stop",
                       "hey hermes, stop", "ok stop", "okay stop", "«Stop»", "Prometheus, stop."] {
            precondition(VoiceIntent.isStopCommand(phrase), "stop command: \(phrase)")
            precondition(VoiceIntent.classify(phrase, turnRunning: false) == .stopSpeaking, "stops speech: \(phrase)")
        }
        for phrase in ["stop listening", "that's all", "That’s all.", "that is all", "end conversation",
                       "end the conversation", "goodbye", "bye", "good bye"] {
            precondition(VoiceIntent.isStopCommand(phrase), "stop command: \(phrase)")
            precondition(VoiceIntent.classify(phrase, turnRunning: true) == .endVoice, "ends voice: \(phrase)")
        }
        for phrase in ["stop the docker container", "how do I stop a running process", "can you stop the deployment",
                       "stop the music and play something else", "don't stop now", "the bus stop is closed",
                       "", "  ", "hermes", "hey hermes", "ok", "okay", "hey", "hello", "yes", "what time is it", "thanks"] {
            precondition(!VoiceIntent.isStopCommand(phrase), "not a stop command: \(phrase)")
        }
        // Unicode forms: a decomposed accent and full-width punctuation still match.
        precondition(VoiceIntent.isStopCommand("ＳＴＯＰ！"), "compatibility forms are composed")

        // While a turn runs: the cancel phrases stop the task; a bare stop or cancel only stops speech.
        for phrase in ["cancel that", "Cancel it.", "cancel the task", "stop that", "Stop the task", "never mind",
                       "forget it", "forget that", "scrap that", "abort", "abort that", "hermes, cancel that"] {
            precondition(VoiceIntent.classify(phrase, turnRunning: true) == .stopTask, "stops the task: \(phrase)")
        }
        precondition(VoiceIntent.classify("stop", turnRunning: true) == .stopSpeaking)
        precondition(VoiceIntent.classify("cancel", turnRunning: true) == .stopSpeaking)
        precondition(VoiceIntent.classify("stop the task", turnRunning: false) == .newTurn("stop the task"),
                     "with nothing running it is just words")
        precondition(VoiceIntent.classify("cancel that", turnRunning: false) == .newTurn("cancel that"))
        precondition(VoiceIntent.classify("never mind", turnRunning: false) == .stopSpeaking)

        // Anything else: a steer while a turn runs, otherwise a new turn.
        precondition(VoiceIntent.classify(" Use the staging database instead. ", turnRunning: true)
                     == .steer("Use the staging database instead."))
        precondition(VoiceIntent.classify("stop the docker container", turnRunning: true)
                     == .steer("stop the docker container"))
        precondition(VoiceIntent.classify("What's the weather in Oakland?", turnRunning: false)
                     == .newTurn("What's the weather in Oakland?"))
        precondition(VoiceIntent.classify("", turnRunning: true) == .ignore)
        precondition(VoiceIntent.classify(" ... ", turnRunning: false) == .ignore)
    }

    static func echo() {
        let korean = "맞아요. 사용자가 마이크를 끄는 게 아니라 앱이 제 음성은 에코 제거로 걸러내고 실제 사용자 음성만 끼어들기로 받아야 해요."
        precondition(VoiceEchoGuard.isEcho(korean, spoken: korean), "near-verbatim repeat")
        precondition(VoiceEchoGuard.isEcho("네 방금 네 방금도 제 답변이 그대로 다시 입력됐어요.", spoken: "네, 방금도 제 답변이 그대로 다시 입력됐어요."),
                     "leading stutter")
        precondition(!VoiceEchoGuard.isEcho("actually can you also check my calendar for tomorrow",
                                            spoken: "The weather today is sunny with a light breeze from the west."))
        precondition(!VoiceEchoGuard.isEcho("stop", spoken: "I've finished summarizing the document you shared earlier."))
        let summary = "Sure, here's a summary of what we found. The build failed because of a missing dependency in the "
            + "lockfile. I've already gone ahead and regenerated it, and the tests are passing again locally. Let "
            + "me know if you'd like me to open a PR for this or if you want to review the diff first before I do "
            + "anything else."
        precondition(VoiceEchoGuard.isEcho("Sure, here's a summary of what we found.", spoken: summary), "fragment")
        precondition(VoiceEchoGuard.isEcho("the smoke tests passed without any errors",
                                           spoken: "The deployment finished successfully. All three services came up healthy, and the smoke tests passed without any errors."),
                     "fragment from the middle")
        precondition(!VoiceEchoGuard.isEcho("yes", spoken: "Yes, I can help with that -- let me pull up the details for you."))
        precondition(VoiceEchoGuard.isEcho("所有三个服务都正常运行状态良好", spoken: "部署已经成功完成。所有三个服务都正常运行状态良好,冒烟测试也全部通过,没有发现任何错误。"),
                     "no-whitespace language")
        precondition(!VoiceEchoGuard.isEcho("", spoken: "hello") && !VoiceEchoGuard.isEcho("hello", spoken: "")
                     && !VoiceEchoGuard.isEcho("", spoken: ""))
        precondition(VoiceEchoGuard.isEcho("  SURE,   I can help with that   right away.  ", spoken: "Sure, I can help with that right away."))
        let spoken = "This is a moderately similar sentence about testing."
        let heard = "This is a rather different sentence about coding."
        precondition(VoiceEchoGuard.isEcho(heard, spoken: spoken, threshold: 0.5))
        precondition(!VoiceEchoGuard.isEcho(heard, spoken: spoken, threshold: 0.95))
        // The contract's 10-character floor: a short genuine reply that matches the speech is kept.
        precondition(!VoiceEchoGuard.isEcho("Okay.", spoken: "Okay."), "under 10 characters is never echo")
        precondition(VoiceEchoGuard.isEcho("Checking that", spoken: "Checking that now."), "10+ characters")

        // difflib.SequenceMatcher(None, a, b).ratio() reference values from CPython.
        func ratio(_ a: String, _ b: String) -> Double { VoiceEchoGuard.ratio(Array(a.unicodeScalars), Array(b.unicodeScalars)) }
        precondition(abs(ratio("abcd", "bcde") - 0.75) < 1e-12)
        precondition(abs(ratio("This is a rather different sentence about coding.",
                               "This is a moderately similar sentence about testing.") - 0.693069306930693) < 1e-12)
        precondition(ratio("", "") == 1)
        let autojunk = ratio("the smoke tests passed without any errors",
                             String(repeating: "The deployment finished successfully. ", count: 6).lowercased())
        precondition(abs(autojunk - 0.02973977695167286) < 1e-12, "autojunk like CPython: \(autojunk)")

        // What the phone remembers having said: playing, or ended within 3 s of the utterance start.
        var memory = VoiceSpokenMemory()
        memory.started("Checking that now.", at: 1_000)
        memory.started("I found it.", at: 2_000)
        precondition(memory.text(forUtteranceStartingAt: 2_500) == "Checking that now. I found it.")
        memory.stopped(at: 3_000)
        precondition(memory.text(forUtteranceStartingAt: 6_000) == "Checking that now. I found it.")
        precondition(memory.text(forUtteranceStartingAt: 6_001) == "", "silence long enough means no echo")
    }

    static func bargeGate() {
        // A cough has no playback action; voiced frames plus new words barge in once.
        var gate = VoiceBargeGate()
        var now = 0
        func talk(_ voiced: Bool, playing: Bool = true) {
            now += 100
            gate.frame(voiced: voiced, durationMs: 100, playing: playing, nowMs: now)
        }
        func words() -> Bool {
            gate.confirm(transcript: "Use the staging database.", spoken: "Here is the current status.", nowMs: now)
        }
        talk(true, playing: false)
        precondition(gate.candidateAtMs == nil, "speech with nothing playing is not talk-over")
        talk(true)
        precondition(gate.candidateAtMs == now && !words(), "a candidate doesn't cut")
        talk(false); talk(false)
        gate.tick(nowMs: now + 1_299)
        precondition(gate.candidateAtMs != nil)
        gate.tick(nowMs: now + 1_300)
        precondition(gate.candidateAtMs == nil, "a cough expires silently")
        now += 1_300
        talk(true); talk(true); talk(true)
        precondition(!words(), "even new words need 300 ms more of voice")
        talk(true)
        precondition(words(), "300 ms more with new words confirms")
        talk(true)
        gate.tick(nowMs: now + 5_000)
        precondition(!words() && gate.tripped, "barge fires once")
        gate.rearm()
        talk(true)
        precondition(gate.candidateAtMs != nil, "the next reply can be barged again")

        // FluidAudio's 256 ms frames: the first starts a candidate; two more allow confirmation.
        var vad = VoiceBargeGate()
        for now in [256, 512, 768] { vad.frame(voiced: true, durationMs: 256, playing: true, nowMs: now) }
        precondition(!vad.confirm(transcript: "Here is the", spoken: "Here is the current status.", nowMs: 768))
        precondition(vad.confirm(transcript: "Use the staging database.", spoken: "Here is the current status.", nowMs: 768))
        // A voiced frame exactly at expiration starts a fresh window, without credit for earlier frames.
        var late = VoiceBargeGate()
        late.frame(voiced: true, durationMs: 256, playing: true, nowMs: 0)
        late.frame(voiced: true, durationMs: 256, playing: true, nowMs: 1_500)
        precondition(late.candidateAtMs == 1_500 && late.voicedMs == 0)
    }
}
