import Foundation

/// The simulator demo end to end on the host: the scripted recognizer says its lines, the real client sends voice
/// turns to the demo bridge, the canned fixture stream comes back through the real parser, and the silent player
/// "plays" it, paced by its samples. This is what `-HMDemo 1 -HMDemoVoice 1` gives the screens in a Debug build.
@main
struct VoiceDemoTests {
    @MainActor static func main() async throws {
        UserDefaults.standard.setVolatileDomain([DemoMode.sampleKey: true, "HMDemoVoice": true], forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain([:], forName: UserDefaults.argumentDomain) }
        API.activate(DemoMode.login)
        let caps = try await API.shared.capabilities()
        precondition(VoiceDemoBridge.advertised && caps.voice, "the demo lists voice_v1")

        let chat = DemoAPIChat()
        let session = VoiceSession.demo(chat: chat, lines: [.init(text: "Where is the bug in the scroll handler?", afterMs: 300),
                                                            .init(text: "Can you also check the tests?", afterMs: 300)],
                                    playbackSpeed: 20)  // 20x: the reply's 940 ms of audio plays in under 50 ms
        var seen: [VoiceState] = []
        // Every transition, in order, as it happens: a short state cannot be missed the way it can by polling.
        session.onTransition = { state in if seen.last != state { seen.append(state) } }
        await session.start()
        precondition(session.voiceSessionID?.hasPrefix("vs_") == true, "a voice session on the demo bridge")
        for _ in 0..<400 where chat.sent.count < 2 || session.state != .listening {
            try await Task.sleep(for: .milliseconds(25))
        }
        try await Task.sleep(for: .milliseconds(300))
        session.end()
        await session.settle()

        func saw(_ state: VoiceState) -> Bool { seen.contains(state) }
        precondition(saw(.preparing(progress: 0.5)), "preparing shows progress: \(seen)")
        precondition(seen.contains { if case .hearing(let words) = $0 { return words.hasPrefix("Where is") } else { return false } },
                     "hearing shows the words so far")
        precondition(saw(.sending(text: "Where is the bug in the scroll handler?")), "the line goes out as a turn")
        precondition(saw(.speaking(caption: "Checking that now.", utteranceID: "u_ack1")), "the ack is spoken")
        precondition(saw(.speaking(caption: "I found it. It’s in the scroll handler — café test.", utteranceID: "u_r1")),
                     "the reply is spoken with its caption")
        precondition(saw(.sending(text: "Can you also check the tests?")), "the second line goes out")
        precondition(chat.sent == ["turn_a", "turn_b"], "the demo bridge answered both voice turns: \(chat.sent)")
        precondition(session.state == .idle, "ended")
        precondition(VoiceDemoBridge.recorded.contains { $0.method == "DELETE" && $0.path.hasPrefix("/m/voice/sessions/vs_") },
                     "ending deletes the voice session")
        try await bargeOverTheReply()
        try await endOfUtteranceInThePause()
        try await draftsThroughTheDemo()
        print("VoiceDemo: ok (\(seen.count) states)")
    }

    /// What `-HMDemoVoiceScenario draft-resume` gives the UI test: the demo bridge lists voice_draft_v1; a draft of
    /// "Check the logs today" goes out in the pause and is cancelled when he goes on, the whole line gets a draft of its
    /// own and the send names it, so the bridge uses it. Without drafts the same client sends no draft call and no
    /// `draft` field: build 99's requests.
    @MainActor static func draftsThroughTheDemo() async throws {
        let caps = try await API.shared.capabilities()
        precondition(caps.voiceDrafts, "the demo lists voice_draft_v1 with voice_v1")
        for drafts in [true, false] {
            let chat = DemoAPIChat()
            let session = VoiceSession.demo(chat: chat, lines: VoiceDemoScript.draftResumed, playbackSpeed: 20, drafts: drafts)
            var sent: [String] = []
            session.onTransition = { state in if case .sending(let text) = state { sent.append(text) } }
            await session.start()
            guard let vs = session.voiceSessionID else { preconditionFailure("drafts \(drafts): a voice session") }
            for _ in 0..<600 where sent.isEmpty || session.state != .listening { try await Task.sleep(for: .milliseconds(25)) }
            session.end()
            await session.settle()
            await session.settleDrafts()
            precondition(sent == ["Check the logs today and look for warnings."], "drafts \(drafts): one message: \(sent)")
            // This voice session's requests only: the demo keeps the last 64 of every kind.
            func voiceObject(_ request: VoiceDemoBridge.Request) -> [String: Any]? {
                ((try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any])?["voice"] as? [String: Any]
            }
            guard let send = VoiceDemoBridge.recorded.last(where: { $0.path.hasSuffix("/send-once") && voiceObject($0)?["session"] as? String == vs }),
                  let voice = voiceObject(send) else { preconditionFailure("drafts \(drafts): the voice turn") }
            let calls = VoiceDemoBridge.recorded.filter { $0.path.hasPrefix("/m/voice/sessions/\(vs)/draft") }
            guard drafts else {
                precondition(calls.isEmpty && voice["draft"] == nil, "no drafts: \(calls.map(\.path)) \(voice)")
                continue
            }
            let posted = calls.filter { $0.method == "POST" }.compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
            let opened = posted.compactMap { $0["draft_id"] as? String }
            precondition(posted.compactMap { ($0["text"] as? String).map(VoiceDraft.fold) } == ["check the logs today", "check the logs today and look for warnings"]
                         && opened.count == 2, "each draft holds the words so far: \(posted)")
            let log = VoiceDemoBridge.draftEvents.filter { event in opened.contains { event.hasSuffix(" " + $0) } }
            precondition(log == ["open " + opened[0], "cancel " + opened[0], "open " + opened[1], "used " + opened[1]],
                         "the first part's draft cancelled, the whole line's used: \(log)")
            precondition(voice["draft"] as? String == opened[1], "the send names the second draft: \(voice)")
        }
    }

    /// What `-HMDemoVoiceScenario eou` gives the UI test, at the Patient pace: complete words, then a pause of
    /// 1280 ms, shorter than the 1800 ms hold. The demo's model signals end-of-utterance in the pause. With the
    /// assist the first part goes out there and the rest is never said; with `-HMVoiceEOU 0` the hold restarts when
    /// the words go on, and the line is one message.
    @MainActor static func endOfUtteranceInThePause() async throws {
        for (assist, expected) in [(true, "Check the logs today."), (false, "Check the logs today and look for warnings.")] {
            let chat = DemoAPIChat()
            let session = VoiceSession.demo(chat: chat, lines: VoiceDemoScript.endOfUtterance, playbackSpeed: 20,
                                            replyPace: .patient, endOfUtteranceAssist: assist)
            var sent: [String] = []
            var heardAfter = false
            session.onTransition = { state in
                if case .sending(let text) = state { sent.append(text) }
                else if case .hearing = state, !sent.isEmpty { heardAfter = true }
            }
            await session.start()
            // Bounded (15 s): the script runs on the wall clock, 256 ms a frame.
            for _ in 0..<600 where sent.isEmpty || session.state != .listening {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(600))  // two more frames: words said after the send would show
            session.end()
            await session.settle()
            precondition(sent == [expected], "assist \(assist): \(sent)")
            precondition(!heardAfter, "assist \(assist): nothing more is said once the turn has gone out")
            precondition(chat.sent.count == 1, "one voice turn reached the demo bridge: \(chat.sent)")
            // The send the demo bridge got carries the phone's clock facts, as the real bridge's latency row reads
            // them. With the assist the turn left inside the pause, under the 1800 ms hold; without it, after.
            guard let request = VoiceDemoBridge.recorded.last(where: { $0.path.hasSuffix("/send-once") }),
                  let body = try JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let voice = body["voice"] as? [String: Any], let waited = voice["speech_end_to_send_ms"] as? Int
            else { preconditionFailure("assist \(assist): the voice turn carries its timing") }
            precondition(voice["hold_ms"] as? Int == 1_800, "the Patient hold for complete words: \(voice)")
            precondition(assist ? (1_200..<1_800).contains(waited) : (1_800..<60_000).contains(waited),
                         "assist \(assist): sent \(waited) ms after the last word")
        }
    }

    /// What `-HMDemoVoiceBarge 1 -HMDemoVoiceSlow 4` gives the UI test: the second line is said over the reply, which
    /// stops it (`barge` on the bridge), his words replace the caption, and voice mode listens again.
    @MainActor static func bargeOverTheReply() async throws {
        let chat = DemoAPIChat()
        let session = VoiceSession.demo(chat: chat, lines: VoiceDemoScript.barge, playbackSlowdown: 4)
        var seen: [VoiceState] = []
        session.onTransition = { state in if seen.last != state { seen.append(state) } }
        func barges() -> Int { VoiceDemoBridge.recorded.filter { $0.method == "POST" && $0.path.hasSuffix("/barge") }.count }
        let before = barges()
        await session.start()
        // Bounded (20 s): the script and the slowed audio run on the wall clock.
        for _ in 0..<800 where !(barges() > before && chat.sent.count == 2 && session.state == .listening) {
            try await Task.sleep(for: .milliseconds(25))
        }
        session.end()
        await session.settle()
        let caption = VoiceState.speaking(caption: "I found it. It’s in the scroll handler — café test.", utteranceID: "u_r1")
        guard let shown = seen.firstIndex(of: caption),
              let heard = seen.firstIndex(where: { if case .hearing(let words) = $0 { return words.hasPrefix("Wait") } else { return false } })
        else { preconditionFailure("the caption, then his words: \(seen)") }
        precondition(shown < heard, "the caption is up before he talks over it: \(seen)")
        precondition(!seen[heard...].contains(caption), "the cut reply never comes back")
        precondition(barges() == before + 1, "one barge")
        precondition(seen[heard...].contains(.listening), "voice mode listens again: \(seen)")
        precondition(chat.sent == ["turn_a", "turn_b"], "his words over the reply went out as the next voice turn: \(chat.sent)")
    }
}

/// Sends voice turns straight through the client, as ChatModel's send does.
@MainActor
final class DemoAPIChat: VoiceChat {
    var runningTurnID: String?
    var sent: [String] = []
    func sendVoiceTurn(_ text: String, voiceSession: String, timing: VoiceSendTiming?) async -> Bool {
        guard let turn = try? await API.shared.startRun(profile: "default", session: DemoMode.chatID, text: text,
                                                       choice: .botDefault, submission: UUID(), voiceSession: voiceSession,
                                                       voiceTiming: timing)
        else { return false }
        sent.append(turn)
        return true
    }
    func steerSpoken(_ text: String, voiceSession: String?) async -> Bool { false }
    func stopTurn() async {}
    var draftChat: (profile: String, session: String)? { runningTurnID == nil ? ("default", DemoMode.chatID) : nil }
}
