import Foundation

/// The shared stream fixture (docs/voice/fixtures/stream.bin), rebuilt in code so the demo bridge can serve it
/// without shipping the file. `Tests/VoiceAPITests.swift` checks it is byte-identical to the file. PCM byte i
/// of the k-th PCM frame is (k + 7 i) mod 251: a test pattern, not speech.
enum VoiceDemoStream {
    enum Piece { case event(String), pcm(bytes: Int) }

    static let pieces: [Piece] = [
        .event(#"{"type":"sentence_start","index":0,"utterance_id":"u_ack1","turn_id":"turn_a","kind":"ack","spoken":"Checking that now."}"#),
        .pcm(bytes: 4_800), .pcm(bytes: 9_600),
        .event(#"{"type":"keepalive"}"#),
        .event(#"{"type":"sentence_start","index":1,"utterance_id":"u_r1","turn_id":"turn_a","kind":"reply","spoken":"I found it. It’s in the scroll handler — café test."}"#),
        .pcm(bytes: 15_360), .pcm(bytes: 2), .pcm(bytes: 15_360),
        .event(#"{"type":"turn_end","turn_id":"turn_a"}"#),
        .event(#"{"type":"sentence_start","index":2,"utterance_id":"u_r2","turn_id":"turn_b","kind":"reply","spoken":"This one gets cut off."}"#),
        .pcm(bytes: 7_680),
        .event(#"{"type":"flushed"}"#),
        .event(#"{"type":"future_event_clients_must_ignore","x":1}"#),
        .event(#"{"type":"end"}"#),
    ]

    /// Every frame of the fixture, encoded.
    static var frames: [Data] {
        var pcmOrdinal = 0
        return pieces.map { piece in
            switch piece {
            case .event(let json): return frame(type: 1, payload: Data(json.utf8))
            case .pcm(let count):
                pcmOrdinal += 1
                let k = pcmOrdinal
                return frame(type: 2, payload: Data((0..<count).map { UInt8((k + 7 * $0) % 251) }))
            }
        }
    }

    /// The fixture cut where a demo bridge would send it: turn_a's reply after the first voice turn, turn_b's
    /// cut-off reply after the second, and `end` only when the voice session is deleted.
    static var segments: (turnA: Data, turnB: Data, end: Data) {
        let all = frames
        return (all[0..<9].reduce(Data(), +), all[9..<13].reduce(Data(), +), all[13])
    }

    static func frame(type: UInt8, payload: Data) -> Data {
        let n = UInt32(payload.count)
        return Data([type, UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)]) + payload
    }
}

/// The demo bridge's voice routes (sample mode and `-HMDemo 1`), so the real client, parser and player run
/// with no Mac and no speech service. `-HMDemoVoice 1` lists `voice_v1`; `-HMDemoVoiceDown 1` answers 503 like
/// a bridge whose speech service is off. Requests are kept (the last 64) so tests can read what was sent.
enum VoiceDemoBridge {
    struct Request: Sendable { let method: String; let path: String; let body: Data }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var sessions: Set<String> = []
    nonisolated(unsafe) private static var readers: [String: VoiceDemoReader] = [:]
    nonisolated(unsafe) private static var voiceTurns = 0
    nonisolated(unsafe) private static var log: [Request] = []
    /// One open draft per voice session (contract v1.4 "Drafts"), and what became of each, in order.
    nonisolated(unsafe) private static var drafts: [String: (id: String, text: String)] = [:]
    nonisolated(unsafe) private static var draftLog: [String] = []
    /// Drafts each voice session cancelled since its last send.
    nonisolated(unsafe) private static var cancelledSinceSend: [String: Int] = [:]

    /// `-HMDemoVoice 1` and `-HMDemoVoiceDown 1` exist only in Debug builds and in the host tests (`-D HM_VOICE_DEMO`
    /// in Tests/run-swift.sh): a Release build, sample mode included, never lists voice_v1 and carries neither name.
    static var advertised: Bool {
        #if DEBUG || HM_VOICE_DEMO
        return DemoMode.isOn && flag("HMDemoVoice")
        #else
        return false
        #endif
    }

    /// The demo's speech service is off: every voice route answers 503.
    static var serviceDown: Bool {
        #if DEBUG || HM_VOICE_DEMO
        return flag("HMDemoVoiceDown")
        #else
        return false
        #endif
    }

    static var recorded: [Request] { lock.withLock { log } }

    #if HM_VOICE_DEMO
    /// Set by the host tests, and only there: a Mac that went silent. It hears a message, or that a chat is wanted, and never
    /// answers.
    nonisolated(unsafe) static var takesNothing = false
    #endif

    /// What the demo bridge did with drafts, oldest first: `open <id>`, `cancel <id>`, and for every voice send
    /// `used <id>`, `mismatch <id>` or `none`, as the real bridge's latency row names them.
    static var draftEvents: [String] { lock.withLock { draftLog } }

    /// Appended to the sample reply of a voice turn that used its draft, so a screen test can see the bridge's verdict.
    static let draftUsedNote = " (Started from your draft.)"

    /// What the demo bridge says about drafts at the end of a voice turn's sample reply: whether the send used its
    /// draft, and how many drafts the phone cancelled since the last send. Empty when no draft was involved.
    static func replyNote(for turn: VoiceTurn?) -> String {
        guard let turn else { return "" }
        return (turn.usedDraft ? draftUsedNote : "") + (turn.cancelledDrafts > 0 ? " (Drafts cancelled: \(turn.cancelledDrafts).)" : "")
    }

    static func record(method: String, path: String, body: Data) {
        lock.withLock {
            log.append(Request(method: method, path: path, body: body))
            if log.count > 64 { log.removeFirst(log.count - 64) }
        }
    }

    private static func noteDraft(_ event: String) {
        draftLog.append(event)
        if draftLog.count > 64 { draftLog.removeFirst(draftLog.count - 64) }
    }

    /// A voice turn the demo answers: the fixture's turn id, whether the send confirmed the open draft, and how many
    /// drafts the phone cancelled on this voice session since its previous send.
    struct VoiceTurn: Equatable, Sendable { let id: String; let usedDraft: Bool; var cancelledDrafts = 0 }

    /// A send carrying `voice`: the demo answers as the bridge would, speaking the next canned reply on that voice
    /// session. A send uses the session's open draft only when it names it and its words fold to the draft's; either
    /// way the draft is gone after the send. Nil for a text send or an unknown voice session.
    static func voiceTurn(_ body: [String: Any]) -> VoiceTurn? {
        guard let voice = body["voice"] as? [String: Any], let session = voice["session"] as? String else { return nil }
        let named = voice["draft"] as? String
        let words = body["text"] as? String ?? ""
        let (known, turn, reader, used, cancelled) = lock.withLock { () -> (Bool, Int, VoiceDemoReader?, Bool, Int) in
            guard sessions.contains(session) else { return (false, 0, nil, false, 0) }
            voiceTurns += 1
            let open = drafts.removeValue(forKey: session)
            let used = named != nil && open?.id == named && VoiceDraft.fold(open?.text ?? "") == VoiceDraft.fold(words)
            noteDraft(named.map { (used ? "used " : "mismatch ") + $0 } ?? "none")
            return (true, voiceTurns, readers[session], used, cancelledSinceSend.removeValue(forKey: session) ?? 0)
        }
        guard known else { return nil }  // an unknown session: the turn runs as text
        let segments = VoiceDemoStream.segments
        reader?.push(turn % 2 == 1 ? segments.turnA : segments.turnB, after: 0.5)
        return VoiceTurn(id: turn % 2 == 1 ? "turn_a" : "turn_b", usedDraft: used, cancelledDrafts: cancelled)
    }

    /// Answers `/m/voice/...`; false for any other path.
    static func handle(_ proto: DemoURLProtocol, method: String, path: String, body: [String: Any]) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 3, parts[0] == "m", parts[1] == "voice", parts[2] == "sessions" else { return false }
        if serviceDown {
            proto.respond(503, ["error": "The speech service on the Mac is not running."])
            return true
        }
        if method == "POST", parts.count == 3 {
            let id = "vs_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(16)
            lock.withLock { _ = sessions.insert(id) }
            proto.respond(200, ["voice_session": id, "rate": 24_000, "format": "s16le", "channels": 1])
            return true
        }
        guard parts.count >= 4, lock.withLock({ sessions.contains(parts[3]) }) else {
            proto.respond(404, ["error": "unknown voice session"])
            return true
        }
        let session = parts[3]
        // The route after the session id: nothing, one name (`audio`, `barge`, ...) or `draft/<id>`.
        let tail = Array(parts.dropFirst(4))
        switch (method, tail.first ?? "", tail.count) {
        case ("GET", "audio", 1):
            let reader = VoiceDemoReader(proto)
            let old = lock.withLock { () -> VoiceDemoReader? in
                defer { readers[session] = reader }
                return readers[session]
            }
            old?.finish()  // one reader at a time: the new one replaces the old
            reader.open()
        case ("POST", "attach", 1):
            let turn = body["turn_id"] as? String ?? ""
            if turn.hasPrefix("turn_") { proto.respond(200, ["ok": true]) } else { proto.respond(404, ["error": "unknown turn"]) }
        case ("POST", "barge", 1):
            lock.withLock { readers[session] }?.push(VoiceDemoStream.frame(type: 1, payload: Data(#"{"type":"flushed"}"#.utf8)), after: 0)
            proto.respond(200, ["ok": true])
        case ("POST", "say", 1):
            let kind = body["kind"] as? String ?? ""
            guard ["status", "notice"].contains(kind), let text = body["text"] as? String, !text.isEmpty else {
                proto.respond(400, ["error": "bad say"])
                return true
            }
            let event = ["type": "sentence_start", "index": 0, "utterance_id": "u_say", "kind": kind, "spoken": text] as [String: Any]
            let json = (try? JSONSerialization.data(withJSONObject: event)) ?? Data()
            let pcm = VoiceDemoStream.frame(type: 2, payload: Data(count: 4_800))
            lock.withLock { readers[session] }?.push(VoiceDemoStream.frame(type: 1, payload: json) + pcm, after: 0.2)
            proto.respond(200, ["ok": true])
        case ("POST", "feedback", 1):
            let signal = body["signal"] as? String ?? ""
            if VoiceFeedbackSignal(rawValue: signal) == nil { proto.respond(400, ["error": "unknown signal"]) }
            else { proto.respond(200, ["ok": true]) }
        case ("POST", "draft", 1):
            // A new draft replaces the old one. The demo answers nothing from it: only the send makes a reply.
            guard let id = body["draft_id"] as? String, VoiceDraft.isValidID(id), body["profile"] is String,
                  body["session"] is String, let text = body["text"] as? String, !text.isEmpty else {
                proto.respond(400, ["error": "bad draft"])
                return true
            }
            lock.withLock {
                drafts[session] = (id, text)
                noteDraft("open " + id)
            }
            proto.respond(202, ["draft_id": id])
        case ("DELETE", "draft", 2):
            lock.withLock {
                if drafts[session]?.id == tail[1] { drafts[session] = nil }
                cancelledSinceSend[session, default: 0] += 1
                noteDraft("cancel " + tail[1])
            }
            proto.respond(200, ["ok": true])
        case ("DELETE", "", 0):
            let reader = lock.withLock { () -> VoiceDemoReader? in
                sessions.remove(session)
                drafts[session] = nil
                cancelledSinceSend[session] = nil
                return readers.removeValue(forKey: session)
            }
            reader?.push(VoiceDemoStream.segments.end, after: 0, thenFinish: true)
            proto.respond(200, ["ok": true])
        default:
            proto.respond(404, ["error": "not found"])
        }
        return true
    }

    private static func flag(_ key: String) -> Bool {
        UserDefaults.standard.bool(forKey: key) || ProcessInfo.processInfo.environment[key] == "1"
    }
}

/// One open demo audio stream. URLProtocol clients must be called on the loading thread, so every write is
/// scheduled on that thread's run loop.
final class VoiceDemoReader: @unchecked Sendable {
    private weak var proto: DemoURLProtocol?
    private let runLoop: CFRunLoop
    private var finished = false

    init(_ proto: DemoURLProtocol) {
        self.proto = proto
        runLoop = CFRunLoopGetCurrent()
    }

    func open() {
        guard let proto, let url = proto.request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                  "Content-Type": "application/x-prometheus-voice", "Cache-Control": "no-store",
                  "X-Accel-Buffering": "no", "Connection": "close"]) else { return }
        proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    func push(_ data: Data, after delay: TimeInterval, thenFinish: Bool = false) {
        let deliver: () -> Void = { [self] in
            guard !finished, let proto else { return }
            proto.client?.urlProtocol(proto, didLoad: data)
            if thenFinish { finished = true; proto.client?.urlProtocolDidFinishLoading(proto) }
        }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
            if delay <= 0 { return deliver() }
            let timer = Timer(timeInterval: delay, repeats: false) { _ in deliver() }
            RunLoop.current.add(timer, forMode: .common)
        }
        CFRunLoopWakeUp(runLoop)
    }

    func finish() {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [self] in
            guard !finished, let proto else { return }
            finished = true
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
        CFRunLoopWakeUp(runLoop)
    }
}
