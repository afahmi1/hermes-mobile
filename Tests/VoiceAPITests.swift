import Foundation

/// The voice client against the demo bridge (DemoServer.swift + Voice/VoiceDemoBridge.swift): every contract route,
/// the `voice` field on send, `spoken` on steer, `voice_v1` from capabilities, and text requests unchanged.
@main
struct VoiceAPITests {
    static func main() async throws {
        // The demo's canned stream is the shared fixture, byte for byte.
        let fixture = try Data(contentsOf: URL(fileURLWithPath: "docs/voice/fixtures/stream.bin"))
        precondition(VoiceDemoStream.frames.reduce(Data(), +) == fixture, "the demo stream is stream.bin")
        let segments = VoiceDemoStream.segments
        precondition(segments.turnA + segments.turnB + segments.end == fixture)

        // Flags go in the in-memory argument domain, as launch arguments would: nothing is written to disk.
        flags = [DemoMode.sampleKey: true]
        defer { flags = [:] }
        API.activate(DemoMode.login)
        let api = API.shared

        // Capabilities: no voice entry point unless the bridge lists voice_v1.
        let before = try await api.capabilities()
        precondition(!before.voice, "no voice_v1 by default")
        flags["HMDemoVoice"] = true
        let after = try await api.capabilities()
        precondition(after.voice, "voice_v1 read from capabilities")

        // Text requests are byte-identical to the bodies built before voice mode existed, compared in sorted key order:
        // JSONSerialization writes a Swift dictionary in its per-instance hash order, so even the same code sends
        // the same fields in a different order from one request to the next (probed: 9 orders in 50 builds).
        let submission = UUID()
        let picked = RuntimeChoice(provider: "openai", model: "gpt-5", effort: "high")
        _ = try await api.startRun(profile: "default", session: DemoMode.chatID, text: "Plain words", choice: picked,
                                   projectContext: "birds", submission: submission)
        let expected: [String: Any] = ["provider": "openai", "model": "gpt-5", "effort": "high", "text": "Plain words",
                                       "project_context": "birds", "submission_id": submission.uuidString]
        let textSend = lastRequest(suffix: "/send-once")
        precondition(canonical(textSend.body) == canonical(expected),
                     "text send unchanged: \(String(decoding: textSend.body, as: UTF8.self))")
        precondition(object(textSend.body)["voice"] == nil)
        _ = try? await api.followUp(run: "turn_x", mode: "steer", text: "Typed steer", submission: submission, choice: .botDefault)
        let typed: [String: Any] = ["text": "Typed steer", "submission_id": submission.uuidString]
        precondition(canonical(lastRequest(suffix: "/steer").body) == canonical(typed), "typed steer unchanged")
        _ = try await api.startRun(profile: "default", session: DemoMode.chatID, text: "Default bot", choice: .botDefault)
        let legacy: [String: Any] = ["text": "Default bot"]
        precondition(canonical(lastRequest(suffix: "/send").body) == canonical(legacy), "plain send unchanged")

        // A voice session and its audio stream.
        let info = try await api.createVoiceSession(voice: nil, tone: nil)
        precondition(info.id.hasPrefix("vs_") && info.rate == 24_000 && info.format == "s16le" && info.channels == 1)
        let reader = FrameCollector(api.voiceAudio(session: info.id))

        // A voice turn: the send carries {"voice": {"session"}}, and the reply's audio arrives on the stream.
        let turn = try await api.startRun(profile: "default", session: DemoMode.chatID, text: "Where is the bug?",
                                          choice: .botDefault, submission: UUID(), voiceSession: info.id)
        precondition(turn == "turn_a", "demo voice turn id: \(turn)")
        let voiceSend = object(lastRequest(suffix: "/send-once").body)
        precondition((voiceSend["voice"] as? [String: Any])?["session"] as? String == info.id, "voice field on send")
        precondition(canonical(voiceSend["voice"] as? [String: Any] ?? [:]) == canonical(["session": info.id]),
                     "with no timing the voice object is {session}, as it was")
        precondition(voiceSend["text"] as? String == "Where is the bug?")

        // The phone's clock facts ride in the same object as two integers; the bridge keeps each only from 0 to
        // 59999, so anything else is left out. (An unknown session keeps the demo from speaking a second reply.)
        _ = try await api.startRun(profile: "default", session: DemoMode.chatID, text: "Timed", choice: .botDefault,
                                   submission: UUID(), voiceSession: "vs_unknown",
                                   voiceTiming: VoiceSendTiming(speechEndToSendMs: 412, holdMs: 1_100))
        let timed = object(lastRequest(suffix: "/send-once").body)["voice"] as? [String: Any] ?? [:]
        precondition(canonical(timed) == canonical(["session": "vs_unknown", "speech_end_to_send_ms": 412, "hold_ms": 1_100]),
                     "timing on send: \(timed)")
        precondition(timed["speech_end_to_send_ms"] is Int && !(timed["speech_end_to_send_ms"] is Bool), "an integer on the wire")
        _ = try await api.startRun(profile: "default", session: DemoMode.chatID, text: "Timed", choice: .botDefault,
                                   submission: UUID(), voiceTiming: VoiceSendTiming(speechEndToSendMs: 412, holdMs: 1_100))
        precondition(object(lastRequest(suffix: "/send-once").body)["voice"] == nil, "timing alone never makes a voice turn")
        precondition(VoiceSendTiming(speechEndToSendMs: 0, holdMs: 59_999).fields == ["speech_end_to_send_ms": 0, "hold_ms": 59_999])
        precondition(VoiceSendTiming(speechEndToSendMs: -1, holdMs: 60_000).fields.isEmpty, "out of the bridge's range")
        precondition(VoiceSendTiming(speechEndToSendMs: 61_000, holdMs: 700).fields == ["hold_ms": 700], "each on its own")
        precondition(VoiceSendTiming(speechEndToSendMs: 350, holdMs: nil).fields == ["speech_end_to_send_ms": 350], "Hold to talk has no hold")
        // A staged send keeps its timing for a retry, and a send staged by an older build still reads.
        let staged = PendingSend(id: UUID(), text: "Timed", choice: .botDefault, project: nil, attachments: nil,
                                 voiceSession: info.id, voiceTiming: VoiceSendTiming(speechEndToSendMs: 412, holdMs: 1_100))
        let stagedData = try JSONEncoder().encode(staged)
        let restaged = try JSONDecoder().decode(PendingSend.self, from: stagedData)
        precondition(restaged.voiceTiming == staged.voiceTiming, "the timing survives a relaunch")
        var older = object(stagedData)
        older["voiceTiming"] = nil
        let read = try JSONDecoder().decode(PendingSend.self, from: JSONSerialization.data(withJSONObject: older))
        precondition(read.voiceTiming == nil && read.voiceSession == info.id, "a send staged before this build")
        try await reader.wait { $0.count >= 9 }
        var parser = VoiceFrameParser()
        let turnAFrames = try parser.feed(segments.turnA)
        precondition(turnAFrames == Array(reader.frames.prefix(9)), "turn_a's frames arrive intact")

        // A spoken steer.
        _ = try? await api.followUp(run: "turn_a", mode: "steer", text: "Use staging", submission: UUID(),
                                    choice: .botDefault, spoken: true)
        precondition(object(lastRequest(suffix: "/steer").body)["spoken"] as? Bool == true, "spoken on steer")

        // attach, barge, say, feedback.
        try await api.attachVoice(session: info.id, turnID: "turn_a")
        precondition(object(lastRequest(suffix: "/attach").body)["turn_id"] as? String == "turn_a")
        do {
            try await api.attachVoice(session: info.id, turnID: "nope")
            preconditionFailure("unknown turn")
        } catch APIError.http(404, _) {}
        try await api.bargeVoice(session: info.id, utteranceID: "u_r1", heardMs: 1_234)
        let barge = object(lastRequest(suffix: "/barge").body)
        precondition(barge["utterance_id"] as? String == "u_r1" && barge["heard_ms"] as? Int == 1_234)
        try await reader.wait { $0.count >= 10 }
        precondition(reader.frames[9] == .event(Data(#"{"type":"flushed"}"#.utf8)), "flushed after barge")
        try await api.sayVoice(session: info.id, text: "Say it again", kind: .notice)
        precondition(object(lastRequest(suffix: "/say").body)["kind"] as? String == "notice")
        try await reader.wait { $0.count >= 12 }
        try await api.voiceFeedback(session: info.id, signal: .misheard, utteranceID: "u_r1", note: nil)
        let feedback = object(lastRequest(suffix: "/feedback").body)
        precondition(feedback["signal"] as? String == "misheard" && feedback["note"] == nil)
        do {
            _ = try await api.callJSON("/m/voice/sessions/\(info.id)/feedback", method: "POST", body: ["signal": "loud"])
            preconditionFailure("unknown signal")
        } catch APIError.http(400, _) {}
        precondition(VoiceFeedbackSignal.allCases.map(\.rawValue) == ["interrupted", "repeat", "thumbs_up", "thumbs_down", "misheard"])
        try await drafts(api, voiceSession: info.id)

        // Delete: the stream ends with `end`, and the session is gone.
        try await api.deleteVoiceSession(session: info.id)
        try await reader.waitForEnd()
        precondition(reader.frames.last == .event(Data(#"{"type":"end"}"#.utf8)), "end comes last")
        do {
            try await api.bargeVoice(session: info.id, utteranceID: nil, heardMs: nil)
            preconditionFailure("deleted session")
        } catch APIError.http(404, _) {}
        let gone = FrameCollector(api.voiceAudio(session: info.id))
        do { try await gone.waitForEnd(); preconditionFailure("audio of a deleted session") } catch APIError.http(404, _) {}

        // The speech service down: 503 with its message.
        flags["HMDemoVoiceDown"] = true
        do {
            _ = try await api.createVoiceSession(voice: nil, tone: nil)
            preconditionFailure("service down")
        } catch APIError.http(503, let message) {
            precondition(message == "The speech service on the Mac is not running.")
        }
        print("VoiceAPI: ok")
    }

    static var flags: [String: Any] = [:] {
        didSet { UserDefaults.standard.setVolatileDomain(flags, forName: UserDefaults.argumentDomain) }
    }

    /// Contract v1.4 "Drafts": the capability, the two draft routes and the send's `draft`, as the wire carries them.
    static func drafts(_ api: API, voiceSession: String) async throws {
        func capabilities(_ features: [String]) throws -> BridgeCapabilities {
            let json: [String: Any] = ["features": features, "device_id": "dev_x", "manage_devices": false]
            return try JSONDecoder().decode(BridgeCapabilities.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let both = try capabilities(["voice_v1", "voice_draft_v1"]), voiceOnly = try capabilities(["voice_v1"]), none = try capabilities([])
        precondition(both.voiceDrafts, "voice_draft_v1 read from capabilities")
        precondition(!voiceOnly.voiceDrafts && !none.voiceDrafts, "no drafts without it")

        // Ids: vd_ and 16 lowercase hex digits, a new one each time.
        let ids = (0..<50).map { _ in VoiceDraft.newID() }
        precondition(ids.allSatisfy(VoiceDraft.isValidID) && Set(ids).count == 50, "\(ids.prefix(3))")
        for bad in ["vd_0123456789abcdeF", "vd_0123456789abcde", "vs_0123456789abcdef", "vd_0123456789abcdefa", ""] {
            precondition(!VoiceDraft.isValidID(bad), bad)
        }
        // Folding: case, punctuation and whitespace, nothing else.
        precondition(VoiceDraft.fold("  Where is the bug, in   the scroll handler?! ") == "where is the bug in the scroll handler")
        precondition(VoiceDraft.fold("It’s in the café — test.") == VoiceDraft.fold("it s in the CAFÉ test"))
        precondition(VoiceDraft.fold("check the logs") != VoiceDraft.fold("check the log"), "words still count")
        let draft = VoiceDraft(profile: "default", session: DemoMode.chatID, text: "Where is the bug in the scroll handler")
        precondition(draft.matches("Where is the bug in the scroll handler?") && !draft.matches("Where is the bug in the scroll"))

        // POST: the four fields exactly; 202 with the id.
        try await api.openVoiceDraft(session: voiceSession, draft: draft)
        let open = lastRequest(suffix: "/draft")
        precondition(open.method == "POST" && open.path == "/m/voice/sessions/\(voiceSession)/draft", open.path)
        precondition(canonical(open.body) == canonical(["draft_id": draft.id, "profile": "default", "session": DemoMode.chatID,
                                                         "text": "Where is the bug in the scroll handler"]),
                     "draft body: \(String(decoding: open.body, as: UTF8.self))")
        // DELETE: the id in the path, no body.
        try await api.cancelVoiceDraft(session: voiceSession, draftID: draft.id)
        let cancel = lastRequest(suffix: "/draft/" + draft.id)
        precondition(cancel.method == "DELETE" && cancel.path == "/m/voice/sessions/\(voiceSession)/draft/\(draft.id)" && cancel.body.isEmpty,
                     "\(cancel.method) \(cancel.path)")
        precondition(VoiceDemoBridge.draftEvents.suffix(2) == ["open " + draft.id, "cancel " + draft.id], "\(VoiceDemoBridge.draftEvents)")
        // Errors come back as the bridge's status, for the session to ignore: 404 for an unknown voice session.
        do {
            try await api.openVoiceDraft(session: "vs_unknown", draft: draft)
            preconditionFailure("unknown voice session")
        } catch APIError.http(404, _) {}

        // The send names the draft in its `voice` object, beside the timing; a malformed id never goes out.
        _ = try await api.startRun(profile: "default", session: DemoMode.chatID, text: "Drafted", choice: .botDefault,
                                   submission: UUID(), voiceSession: "vs_unknown",
                                   voiceTiming: VoiceSendTiming(speechEndToSendMs: 900, holdMs: 1_100, draft: draft.id))
        let named = object(lastRequest(suffix: "/send-once").body)["voice"] as? [String: Any] ?? [:]
        precondition(canonical(named) == canonical(["session": "vs_unknown", "speech_end_to_send_ms": 900, "hold_ms": 1_100,
                                                    "draft": draft.id]), "draft on send: \(named)")
        _ = try await api.startRun(profile: "default", session: DemoMode.chatID, text: "Drafted", choice: .botDefault,
                                   submission: UUID(), voiceSession: "vs_unknown",
                                   voiceTiming: VoiceSendTiming(speechEndToSendMs: 900, holdMs: 1_100, draft: "vd_nope"))
        let malformed = object(lastRequest(suffix: "/send-once").body)["voice"] as? [String: Any] ?? [:]
        precondition(malformed["draft"] == nil && malformed["hold_ms"] as? Int == 1_100, "\(malformed)")
        // A staged send keeps its draft for a retry; one staged before drafts existed reads with none.
        let staged = VoiceSendTiming(speechEndToSendMs: 900, holdMs: 1_100, draft: draft.id)
        let restaged = try JSONDecoder().decode(VoiceSendTiming.self, from: JSONEncoder().encode(staged))
        precondition(restaged == staged, "the draft survives a relaunch: \(restaged)")
        let older = try JSONDecoder().decode(VoiceSendTiming.self, from: Data(#"{"speechEndToSendMs":900,"holdMs":1100}"#.utf8))
        precondition(older == VoiceSendTiming(speechEndToSendMs: 900, holdMs: 1_100) && older.draft == nil)
    }

    static func lastRequest(suffix: String) -> VoiceDemoBridge.Request {
        guard let request = VoiceDemoBridge.recorded.last(where: { $0.path.hasSuffix(suffix) }) else {
            preconditionFailure("no request ending in \(suffix)")
        }
        return request
    }

    static func canonical(_ data: Data) -> Data {
        (try? JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data), options: .sortedKeys)) ?? Data()
    }

    static func canonical(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    }

    static func object(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

/// Reads an audio stream into frames in the background.
final class FrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [VoiceFrameParser.Frame] = []
    private var ended: Result<Void, Error>?
    var frames: [VoiceFrameParser.Frame] { lock.withLock { collected } }

    init(_ stream: AsyncThrowingStream<Data, Error>) {
        Task.detached { [self] in
            var parser = VoiceFrameParser()
            do {
                for try await chunk in stream {
                    let frames = try parser.feed(chunk)
                    lock.withLock { collected += frames }
                }
                lock.withLock { ended = .success(()) }
            } catch {
                lock.withLock { ended = .failure(error) }
            }
        }
    }

    func wait(_ ready: ([VoiceFrameParser.Frame]) -> Bool) async throws {
        for _ in 0..<200 {
            if ready(frames) { return }
            if case .failure(let error)? = lock.withLock({ ended }) { throw error }
            try await Task.sleep(for: .milliseconds(25))
        }
        preconditionFailure("timed out with \(frames.count) frames")
    }

    func waitForEnd() async throws {
        for _ in 0..<200 {
            if let ended = lock.withLock({ ended }) { return try ended.get() }
            try await Task.sleep(for: .milliseconds(25))
        }
        preconditionFailure("stream did not end")
    }
}
