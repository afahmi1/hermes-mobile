import Foundation

/// Contract v1.1, docs/voice/app.md question 7: a spoken steer that reaches the bridge after its turn ended goes as a
/// new voice turn on its voice session, so the reply to it is spoken. The real ChatModel queue against the demo bridge.
@main
struct VoiceSteerTests {
    @MainActor static func main() async throws {
        UserDefaults.standard.setVolatileDomain([DemoMode.sampleKey: true, "HMDemoVoice": true], forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain([:], forName: UserDefaults.argumentDomain) }
        outgoingCarriesTheSession()
        API.activate(DemoMode.login)
        let voice = try await API.shared.createVoiceSession(voice: nil, tone: nil)
        let host = AppModel()  // the chat holds its app weakly: keep it for the whole test
        // A chat of its own per run: repeats share one test home, and a finished run's saved state must not leak in.
        let chat = ChatModel(profile: "default", sessionId: "voice-steer-" + UUID().uuidString, app: host)
        // He already allowed this chat's AI provider (kept in the argument domain: nothing is written to disk).
        UserDefaults.standard.setVolatileDomain([DemoMode.sampleKey: true, "HMDemoVoice": true,
                                                 AIConsent.sampleKey: chat.aiRecipients.map(\.slug)],
                                                forName: UserDefaults.argumentDomain)
        let before = sends().count
        precondition(chat.runningTurnID == nil, "the reply the steer was meant for has ended")

        let saved = await chat.steerSpoken("Use the staging database instead.", voiceSession: voice.id)
        precondition(saved, "the spoken steer is saved first: \(chat.error ?? "")")
        // The queue sends it on its own task; wait for the request (bounded, 5 s).
        for _ in 0..<500 where sends().count == before { try await Task.sleep(for: .milliseconds(10)) }
        guard let send = sends().dropFirst(before).first else {
            preconditionFailure("the steer never went out: \(chat.outgoing) \(VoiceDemoBridge.recorded.map { $0.method + " " + $0.path })")
        }
        let body = try JSONSerialization.jsonObject(with: send.body) as? [String: Any] ?? [:]
        precondition((body["voice"] as? [String: Any])?["session"] as? String == voice.id,
                     "a new voice turn on the same voice session, so its reply is spoken: \(body)")
        precondition(body["text"] as? String == "Use the staging database instead.", "\(body)")
        for _ in 0..<500 where !chat.outgoing.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        precondition(chat.outgoing.isEmpty, "it left the outbox once sent: \(chat.outgoing)")
        precondition(chat.runningTurnID == "turn_a", "the demo bridge started the voice turn: \(chat.runningTurnID ?? "none")")
        await chat.stop()
        try? await API.shared.deleteVoiceSession(session: voice.id)
        withExtendedLifetime(host) {}
        print("VoiceSteer: ok")
    }

    static func sends() -> [VoiceDemoBridge.Request] {
        VoiceDemoBridge.recorded.filter { $0.method == "POST" && ($0.path.hasSuffix("/send") || $0.path.hasSuffix("/send-once")) }
    }

    /// The saved row keeps the voice session through a demotion and a restart; typed steers never get one.
    static func outgoingCarriesTheSession() {
        var spoken = Outgoing(id: UUID(), mode: "steer", text: "use staging", choice: nil, created: Date())
        spoken.spoken = true
        spoken.voiceSession = "vs_1"
        let demoted = spoken.demotedToQueue(note: "The reply it was meant to guide had finished, so it went as a new message.")
        precondition(demoted.mode == "queue" && demoted.voiceSessionForSend == "vs_1", "a demoted spoken steer keeps its session")
        let reloaded = try! JSONDecoder().decode(Outgoing.self, from: JSONEncoder().encode(demoted))
        precondition(reloaded.voiceSessionForSend == "vs_1", "and keeps it on disk")
        var typed = Outgoing(id: UUID(), mode: "steer", text: "typed", choice: nil, created: Date())
        typed.voiceSession = "vs_1"
        precondition(typed.demotedToQueue(note: "").voiceSessionForSend == nil, "a typed steer goes as text")
        // A row saved before this change: the same JSON without the new key.
        var oldRow = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(demoted)) as! [String: Any]
        oldRow.removeValue(forKey: "voiceSession")
        let legacy = try! JSONDecoder().decode(Outgoing.self, from: JSONSerialization.data(withJSONObject: oldRow))
        precondition(legacy.spoken == true && legacy.voiceSessionForSend == nil, "a row saved before this change still reads")
    }
}
