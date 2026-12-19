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
        precondition(voiceSend["text"] as? String == "Where is the bug?")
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
