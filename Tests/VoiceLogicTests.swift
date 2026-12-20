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
        print("VoiceLogic: ok")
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
        // A cough lowers the reply and lets it back; voiced frames plus new words barge in once.
        var gate = VoiceBargeGate()
        var now = 0
        func talk(_ voiced: Bool, playing: Bool = true) -> VoiceBargeGate.Action {
            now += 100
            return gate.frame(voiced: voiced, durationMs: 100, playing: playing, nowMs: now)
        }
        func words() -> VoiceBargeGate.Action {
            gate.confirm(transcript: "Use the staging database.", spoken: "Here is the current status.", nowMs: now)
        }
        precondition(talk(true, playing: false) == .none, "speech with nothing playing is not talk-over")
        precondition(talk(true) == .duck, "talk-over ducks at once")
        precondition(talk(false) == .none && talk(false) == .none)
        precondition(gate.tick(nowMs: now + 1_299) == .none)
        precondition(gate.tick(nowMs: now + 1_300) == .restore, "a cough restores full gain")
        now += 1_300
        precondition(talk(true) == .duck)
        precondition(talk(true) == .none && talk(true) == .none, "200 ms more is not enough")
        precondition(words() == .none, "even new words need 300 ms more of voice")
        precondition(talk(true) == .none && words() == .barge, "300 ms more with new words confirms")
        precondition(talk(true) == .none && words() == .none && gate.tick(nowMs: now + 5_000) == .none, "barge fires once")
        gate.rearm()
        precondition(talk(true) == .duck, "the next reply can be barged again")

        // FluidAudio's 256 ms frames: one voiced frame ducks, two more allow confirmation.
        var vad = VoiceBargeGate()
        precondition(vad.frame(voiced: true, durationMs: 256, playing: true, nowMs: 256) == .duck)
        precondition(vad.frame(voiced: true, durationMs: 256, playing: true, nowMs: 512) == .none)
        precondition(vad.frame(voiced: true, durationMs: 256, playing: true, nowMs: 768) == .none)
        precondition(vad.confirm(transcript: "Here is the", spoken: "Here is the current status.", nowMs: 768) == .none)
        precondition(vad.confirm(transcript: "Use the staging database.", spoken: "Here is the current status.", nowMs: 768) == .barge)
        // A window that runs out on a voiced frame still restores full gain.
        var late = VoiceBargeGate()
        precondition(late.frame(voiced: true, durationMs: 256, playing: true, nowMs: 0) == .duck)
        precondition(late.frame(voiced: true, durationMs: 256, playing: true, nowMs: 1_500) == .restore)
        precondition(late.duckedAtMs == nil && late.voicedMs == 0)
    }
}
