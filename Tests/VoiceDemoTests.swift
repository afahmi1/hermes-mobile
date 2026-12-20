import Foundation

/// The simulator demo end to end on the host: the scripted recognizer says its lines, the real client sends voice
/// turns to the demo bridge, the canned fixture stream comes back through the real parser, and the silent player
/// "plays" it in real time. This is what `-HMDemo 1 -HMDemoVoice 1` gives the screens in a Debug build.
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
                                                            .init(text: "Can you also check the tests?", afterMs: 300)])
        var seen: [VoiceState] = []
        let watch = Task { @MainActor in
            while !Task.isCancelled {
                if seen.last != session.state { seen.append(session.state) }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        await session.start()
        precondition(session.voiceSessionID?.hasPrefix("vs_") == true, "a voice session on the demo bridge")
        for _ in 0..<400 where chat.sent.count < 2 || session.state != .listening {
            try await Task.sleep(for: .milliseconds(25))
        }
        try await Task.sleep(for: .milliseconds(300))
        session.end()
        await session.settle()
        watch.cancel()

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
        print("VoiceDemo: ok (\(seen.count) states)")
    }
}

/// Sends voice turns straight through the client, as ChatModel's send does.
@MainActor
final class DemoAPIChat: VoiceChat {
    var runningTurnID: String?
    var sent: [String] = []
    func sendVoiceTurn(_ text: String, voiceSession: String) async -> Bool {
        guard let turn = try? await API.shared.startRun(profile: "default", session: DemoMode.chatID, text: text,
                                                       choice: .botDefault, submission: UUID(), voiceSession: voiceSession)
        else { return false }
        sent.append(turn)
        return true
    }
    func steerSpoken(_ text: String) async -> Bool { false }
    func stopTurn() async {}
}
