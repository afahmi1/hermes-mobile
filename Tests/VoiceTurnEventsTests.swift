import Foundation

/// Contract v1.4: `run.started` may carry `lane` ("fast" or "agent"), and later bridges may add fields and event names
/// the phone must ignore. The real ChatModel sends voice turns to the demo bridge, whose turn stream carries both, and
/// must show each reply once with no error. A second turn confirms a draft, so its stream says `lane: "fast"`.
@main
struct VoiceTurnEventsTests {
    @MainActor static func main() async throws {
        UserDefaults.standard.setVolatileDomain([DemoMode.sampleKey: true, "HMDemoVoice": true], forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain([:], forName: UserDefaults.argumentDomain) }

        // The fixture really carries what this app doesn't know, and only on voice turns.
        let voiceEvents = DemoURLProtocol.sampleEvents(id: "turn_a", reply: "One two three four five.", lane: "fast")
        precondition(voiceEvents[0]["event"] as? String == "run.started" && voiceEvents[0]["lane"] as? String == "fast"
                     && voiceEvents[0]["future_field_clients_must_ignore"] != nil, "\(voiceEvents[0])")
        precondition(voiceEvents.contains { $0["event"] as? String == "future_event_clients_must_ignore" }, "\(voiceEvents)")
        let textEvents = DemoURLProtocol.sampleEvents(id: "turn_t", reply: "One two three four five.")
        precondition(textEvents.map { $0["event"] as? String } == ["run.started", "message.delta", "message.delta"]
                     && textEvents[0].count == 2, "a text turn's stream is as it was: \(textEvents)")

        API.activate(DemoMode.login)
        let voice = try await API.shared.createVoiceSession(voice: nil, tone: nil)
        let host = AppModel()  // the chat holds its app weakly: keep it for the whole test
        // A chat of its own per run: repeats share one test home, and a finished run's saved state must not leak in.
        let chat = ChatModel(profile: "default", sessionId: "voice-events-" + UUID().uuidString, app: host)
        // He already allowed this chat's AI provider (kept in the argument domain: nothing is written to disk). The bot
        // list loads on its own, so the provider can still read as unknown here: allow both names.
        let allowed = Set(chat.aiRecipients.map(\.slug) + [AIRecipient.unknownSlug, "anthropic"])
        UserDefaults.standard.setVolatileDomain([DemoMode.sampleKey: true, "HMDemoVoice": true, AIConsent.sampleKey: Array(allowed)],
                                                forName: UserDefaults.argumentDomain)

        // An agent-lane turn, then one that confirms its draft (fast lane).
        let first = "Where is the bug in the scroll handler?"
        try await exchange(chat, first, voiceSession: voice.id, draft: nil, expect: DemoFixtures.sampleReply(to: first))
        precondition(VoiceDemoBridge.draftEvents.last == "none", "\(VoiceDemoBridge.draftEvents)")
        let second = "Can you also check the tests?"
        guard let sid = chat.sessionId else { preconditionFailure("the chat has an id") }
        let draft = VoiceDraft(profile: "default", session: sid, text: second)
        try await API.shared.openVoiceDraft(session: voice.id, draft: draft)
        try await exchange(chat, second, voiceSession: voice.id, draft: draft.id,
                           expect: DemoFixtures.sampleReply(to: second) + VoiceDemoBridge.draftUsedNote)
        precondition(VoiceDemoBridge.draftEvents.last == "used " + draft.id, "\(VoiceDemoBridge.draftEvents)")
        try? await API.shared.deleteVoiceSession(session: voice.id)
        withExtendedLifetime(host) {}
        print("VoiceTurnEvents: ok")
    }

    /// One voice turn through the chat's own send, as voice mode sends it; the reply must land once, in full.
    @MainActor static func exchange(_ chat: ChatModel, _ text: String, voiceSession: String, draft: String?, expect reply: String) async throws {
        let sent = await chat.sendVoiceTurn(text, voiceSession: voiceSession,
                                            timing: VoiceSendTiming(speechEndToSendMs: 400, holdMs: 1_100, draft: draft))
        precondition(sent, "the voice turn went out: \(chat.error ?? "")")
        // The demo streams the reply over about two seconds; bounded at 15 s.
        for _ in 0..<1_500 where chat.isRunning || !chat.items.contains(where: { $0.kind == .assistant && $0.text == reply }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        // The demo's sample chat opens with its own short exchange ("Hi."); this turn's reply quotes his words.
        let replies = chat.items.filter { $0.kind == .assistant }
        precondition(!chat.isRunning && chat.error == nil, "the turn finished cleanly: \(chat.error ?? "running")")
        precondition(replies.filter { $0.text == reply }.count == 1 && replies.filter { $0.text.contains(text) }.count == 1,
                     "the reply shows once, whole: \(replies.map(\.text))")
        precondition(!chat.items.contains { $0.kind == .notice }, "no error or stop notice: \(chat.items.map(\.text))")
    }
}
