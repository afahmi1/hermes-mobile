import Foundation

/// The reply to `POST /m/voice/sessions`.
struct VoiceSessionInfo: Equatable, Sendable {
    var id: String
    var rate: Int
    var format: String
    var channels: Int
}

/// `say` kinds the bridge accepts (docs/voice/CONTRACT.md).
enum VoiceSayKind: String, Sendable { case status, notice }

/// The phone's own facts about a voice turn, for the bridge's latency rows (docs/voice/bridge.md) and its fast lane.
/// They ride in the send's `voice` object beside the session. The bridge copies each clock fact only if it is an
/// integer from 0 to 59999, so anything else is left out here and the object is `{"session"}` as before.
struct VoiceSendTiming: Codable, Equatable, Sendable {
    static let limitMs = 60_000

    /// From the last voiced frame to the moment the send starts.
    var speechEndToSendMs: Int?
    /// The silence hold for his pace and these words: what the turn would have waited without the recognizer's
    /// end-of-utterance. Nil in Hold to talk, which has no timer.
    var holdMs: Int?
    /// The draft this send confirms (contract v1.4, "Drafts"): the one open when the send started, whatever its words;
    /// the bridge uses it only when the words match. Kept with the staged send, so a retry names it too; the bridge
    /// ignores a draft it no longer holds.
    var draft: String? = nil

    var fields: [String: Int] {
        var out: [String: Int] = [:]
        if let speechEndToSendMs, (0..<Self.limitMs).contains(speechEndToSendMs) { out["speech_end_to_send_ms"] = speechEndToSendMs }
        if let holdMs, (0..<Self.limitMs).contains(holdMs) { out["hold_ms"] = holdMs }
        return out
    }

    /// The `draft` field for the wire: only a well-formed id goes out.
    var draftField: String? { draft.flatMap { VoiceDraft.isValidID($0) ? $0 : nil } }
}

/// A draft of a hands-free voice turn (docs/voice/CONTRACT.md, v1.4 "Drafts"): the words so far, sent at a pause while
/// the phone still waits out its silence hold, so the Mac can start answering. Only the confirmed send makes a
/// message; a draft that is cancelled or never confirmed leaves nothing in the chat.
struct VoiceDraft: Equatable, Sendable {
    let id: String
    /// The chat the draft is for: its profile and its id on the Mac.
    let profile: String
    let session: String
    let text: String

    init(id: String = VoiceDraft.newID(), profile: String, session: String, text: String) {
        self.id = id
        self.profile = profile
        self.session = session
        self.text = text
    }

    /// `vd_` and 16 lowercase hex digits.
    static func newID() -> String {
        "vd_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(16)
    }

    static func isValidID(_ id: String) -> Bool {
        id.count == 19 && id.hasPrefix("vd_") && id.dropFirst(3).allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// The words as the drafts rule compares them: case, punctuation and whitespace folded. Every character that is
    /// not a letter or a digit counts as a space, then runs of spaces become one and the ends are trimmed.
    static func fold(_ text: String) -> String {
        let spaced = String(text.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " })
        return spaced.split(separator: " ").joined(separator: " ")
    }

    /// The final words are these draft's words.
    func matches(_ words: String) -> Bool { Self.fold(words) == Self.fold(text) }
}

/// Feedback signals, the speech service's names relayed unchanged.
enum VoiceFeedbackSignal: String, Sendable, CaseIterable {
    case interrupted, `repeat`, thumbsUp = "thumbs_up", thumbsDown = "thumbs_down", misheard
}

/// The voice routes of the bridge (docs/voice/CONTRACT.md "Wire: routes"). `API` is the real one; tests and the
/// session use fakes. Every call is behind the bridge's bearer check, like every other route.
protocol VoiceTransport: AnyObject, Sendable {
    func createVoiceSession(voice: String?, tone: String?) async throws -> VoiceSessionInfo
    /// The framed audio stream, as raw bytes in whatever pieces the network delivers.
    func voiceAudio(session: String) -> AsyncThrowingStream<Data, Error>
    func attachVoice(session: String, turnID: String) async throws
    func bargeVoice(session: String, utteranceID: String?, heardMs: Int?) async throws
    func sayVoice(session: String, text: String, kind: VoiceSayKind) async throws
    func voiceFeedback(session: String, signal: VoiceFeedbackSignal, utteranceID: String?, note: String?) async throws
    func deleteVoiceSession(session: String) async throws
    /// Contract v1.4 "Drafts": 202 when the bridge took it, 409 when the chat has a turn running, 404 for an unknown
    /// voice session. Every answer but 202 just means no draft.
    func openVoiceDraft(session: String, draft: VoiceDraft) async throws
    /// `{"ok": true}` whether or not the bridge still holds the draft.
    func cancelVoiceDraft(session: String, draftID: String) async throws
}

extension API: VoiceTransport {
    private static func voicePath(_ session: String, _ tail: String = "") -> String {
        "/m/voice/sessions/" + escapePath(session) + tail
    }

    /// 503 with `{"error"}` when the speech service is down: surfaces as `APIError.http(503, message)`.
    func createVoiceSession(voice: String? = nil, tone: String? = nil) async throws -> VoiceSessionInfo {
        var body: [String: Any] = [:]
        if let voice { body["voice"] = voice }
        if let tone { body["tone"] = tone }
        let obj = try await callJSON("/m/voice/sessions", method: "POST", body: body)
        guard let id = obj["voice_session"] as? String, id.hasPrefix("vs_") else { throw APIError.badResponse }
        return VoiceSessionInfo(id: id, rate: (obj["rate"] as? NSNumber)?.intValue ?? 24_000,
                                format: obj["format"] as? String ?? "s16le",
                                channels: (obj["channels"] as? NSNumber)?.intValue ?? 1)
    }

    func voiceAudio(session: String) -> AsyncThrowingStream<Data, Error> {
        // Audio is never dropped on the phone's side: the player decides what to skip.
        AsyncThrowingStream(bufferingPolicy: .unbounded) { continuation in
            let reader = VoiceAudioReader(continuation)
            do {
                let task = try streamTask(Self.voicePath(session, "/audio"), accept: "application/x-prometheus-voice",
                                          delegate: reader)
                continuation.onTermination = { _ in task.cancel() }
                task.resume()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    func attachVoice(session: String, turnID: String) async throws {
        _ = try await callJSON(Self.voicePath(session, "/attach"), method: "POST", body: ["turn_id": turnID])
    }

    func bargeVoice(session: String, utteranceID: String?, heardMs: Int?) async throws {
        var body: [String: Any] = [:]
        if let utteranceID { body["utterance_id"] = utteranceID }
        if let heardMs { body["heard_ms"] = max(0, heardMs) }
        _ = try await callJSON(Self.voicePath(session, "/barge"), method: "POST", body: body)
    }

    func sayVoice(session: String, text: String, kind: VoiceSayKind) async throws {
        _ = try await callJSON(Self.voicePath(session, "/say"), method: "POST", body: ["text": text, "kind": kind.rawValue])
    }

    func voiceFeedback(session: String, signal: VoiceFeedbackSignal, utteranceID: String?, note: String?) async throws {
        var body: [String: Any] = ["signal": signal.rawValue]
        if let utteranceID { body["utterance_id"] = utteranceID }
        if let note, !note.isEmpty { body["note"] = note }
        _ = try await callJSON(Self.voicePath(session, "/feedback"), method: "POST", body: body)
    }

    func deleteVoiceSession(session: String) async throws {
        _ = try await callJSON(Self.voicePath(session), method: "DELETE")
    }

    func openVoiceDraft(session: String, draft: VoiceDraft) async throws {
        _ = try await callJSON(Self.voicePath(session, "/draft"), method: "POST",
                               body: ["draft_id": draft.id, "profile": draft.profile, "session": draft.session, "text": draft.text])
    }

    func cancelVoiceDraft(session: String, draftID: String) async throws {
        _ = try await callJSON(Self.voicePath(session, "/draft/" + Self.escapePath(draftID)), method: "DELETE")
    }
}

/// Hands the audio route's bytes to an async stream as they arrive. A non-200 answer ends the stream with
/// `APIError.http(status, message)`: 404 means the voice session is gone.
private final class VoiceAudioReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var failure: (status: Int, body: Data)?

    init(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) { self.continuation = continuation }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            continuation.finish(throwing: APIError.badResponse)
            return completionHandler(.cancel)
        }
        #if DEBUG
        NSLog("HMVoice stream status=%d", http.statusCode)
        #endif
        if http.statusCode != 200 { lock.withLock { failure = (http.statusCode, Data()) } }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        #if DEBUG
        NSLog("HMVoice stream read bytes=%d", data.count)
        #endif
        let failed = lock.withLock { () -> Bool in
            guard failure != nil else { return false }
            if failure!.body.count < 4096 { failure!.body.append(data) }
            return true
        }
        if !failed { continuation.yield(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let failure = lock.withLock({ failure }) {
            continuation.finish(throwing: APIError.http(failure.status, API.errorText(failure.body)))
        } else {
            continuation.finish(throwing: error)
        }
    }
}

/// Standby's two routes (docs/voice/STANDBY.md, sections 10 and 14).
extension API {
    /// The Mac's tuning, as the JSON to keep. An answer of another shape is an error, so it never replaces a good one.
    func standbyConfig() async throws -> Data {
        let answer = try await callJSON("/m/standby/config", method: "GET")
        guard (answer["v"] as? NSNumber)?.intValue == 1, answer["tuning"] is [String: Any] else { throw APIError.badResponse }
        return try JSONSerialization.data(withJSONObject: answer, options: [.sortedKeys])
    }

    /// One batch of rows: numbers and fixed words only (`StandbyRow`).
    func postStandbyRows(_ body: [String: Any]) async throws {
        _ = try await callJSON("/m/diagnostics/standby", method: "POST", body: body)
    }
}
