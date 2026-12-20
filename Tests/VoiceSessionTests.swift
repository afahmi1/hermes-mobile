import Foundation

// Fakes for VoiceSession: the bridge, the audio engine, the chat and the clock. Scenarios are below them.

final class FakeTransport: VoiceTransport, @unchecked Sendable {
    struct Call: Equatable { var name: String; var args: [String] }
    private let lock = NSLock()
    private var log: [Call] = []
    private var streams: [AsyncThrowingStream<Data, Error>.Continuation] = []
    var createError: Error?

    var calls: [Call] { lock.withLock { log } }
    func calls(_ name: String) -> [Call] { calls.filter { $0.name == name } }
    var stream: AsyncThrowingStream<Data, Error>.Continuation? { lock.withLock { streams.last } }
    var streamCount: Int { lock.withLock { streams.count } }
    private func note(_ name: String, _ args: [String?] = []) {
        lock.withLock { log.append(Call(name: name, args: args.map { $0 ?? "-" })) }
    }

    func createVoiceSession(voice: String?, tone: String?) async throws -> VoiceSessionInfo {
        note("create")
        if let createError { throw createError }
        return VoiceSessionInfo(id: "vs_test", rate: 24_000, format: "s16le", channels: 1)
    }
    func voiceAudio(session: String) -> AsyncThrowingStream<Data, Error> {
        note("audio", [session])
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        lock.withLock { streams.append(continuation) }
        return stream
    }
    func attachVoice(session: String, turnID: String) async throws { note("attach", [turnID]) }
    func bargeVoice(session: String, utteranceID: String?, heardMs: Int?) async throws {
        note("barge", [utteranceID, heardMs.map(String.init)])
    }
    func sayVoice(session: String, text: String, kind: VoiceSayKind) async throws { note("say", [text, kind.rawValue]) }
    func voiceFeedback(session: String, signal: VoiceFeedbackSignal, utteranceID: String?, note text: String?) async throws {
        note("feedback", [signal.rawValue, utteranceID])
    }
    func deleteVoiceSession(session: String) async throws { note("delete", [session]) }
}

@MainActor
final class FakeAudio: VoiceAudio {
    var onSamples: (@Sendable ([Float]) -> Void)?
    var onEvent: ((VoiceAudioEvent) -> Void)?
    var isRunning = false
    var starts = 0, stops = 0, drops = 0
    var isMuted = false
    var position: VoicePlaybackPosition?
    var begun: [String] = []
    var queuedBytes = 0
    var startError: Error?
    func start(route: VoiceAudioRoute) throws {
        if let startError { throw startError }
        starts += 1
        isRunning = true
    }
    func stop() { stops += 1; isRunning = false; position = nil }
    func beginUtterance(_ id: String) { begun.append(id) }
    func enqueue(pcm: Data) { queuedBytes += pcm.count }
    func dropQueued() { drops += 1; position = nil; queuedBytes = 0 }
}

@MainActor
final class FakeChat: VoiceChat {
    var runningTurnID: String?
    var sends: [(text: String, session: String)] = []
    var steers: [String] = []
    var stops = 0
    var nextTurn = "turn_a"
    func sendVoiceTurn(_ text: String, voiceSession: String) async -> Bool {
        sends.append((text, voiceSession))
        runningTurnID = nextTurn
        return true
    }
    func steerSpoken(_ text: String, voiceSession: String?) async -> Bool { steers.append(text); return true }
    func stopTurn() async { stops += 1; runningTurnID = nil }
}

@MainActor
final class ManualClock: VoiceClock {
    private final class Timer: VoiceTimer {
        let due: Int, action: @MainActor () -> Void
        var cancelled = false
        init(due: Int, action: @escaping @MainActor () -> Void) { self.due = due; self.action = action }
        func cancel() { cancelled = true }
    }
    private(set) var nowMs = 0
    private var timers: [Timer] = []
    func schedule(afterMs: Int, _ action: @escaping @MainActor () -> Void) -> VoiceTimer {
        let timer = Timer(due: nowMs + afterMs, action: action)
        timers.append(timer)
        return timer
    }
    /// A main actor that was busy: time jumps by `ms` first, then every timer that came due fires, in order, late.
    func stall(by ms: Int) {
        let end = nowMs + ms
        nowMs = end
        while let next = timers.filter({ !$0.cancelled && $0.due <= end }).min(by: { $0.due < $1.due }) {
            timers.removeAll { $0 === next }
            next.action()
        }
    }

    /// Moves time forward, firing every timer that comes due, in order, including ones they schedule.
    func advance(by ms: Int) {
        let end = nowMs + ms
        while let next = timers.filter({ !$0.cancelled && $0.due <= end }).min(by: { $0.due < $1.due }) {
            timers.removeAll { $0 === next }
            nowMs = max(nowMs, next.due)
            next.action()
        }
        nowMs = end
    }
}

/// One session with its fakes, and the helpers the scenarios speak through.
@MainActor
final class Rig {
    let transport = FakeTransport()
    let audio = FakeAudio()
    let recognizer = ScriptedVoiceRecognizer()
    let clock = ManualClock()
    let chat = FakeChat()
    var progress: [Double] = []
    var appActive = true
    var micAllowed = true
    lazy var session = VoiceSession(chat: chat, dependencies: VoiceSessionDependencies(
        transport: transport, audio: audio, recognizer: recognizer, clock: clock,
        textPass: { VoiceTextPass.apply($0, personalWords: ["Zayd"]) },
        appIsActive: { [unowned self] in self.appActive },
        requestMicrophone: { [unowned self] in self.micAllowed }))

    func start() async {
        session.onTransition = { [unowned self] state in
            if case .preparing(let p) = state, progress.last != p { progress.append(p) }
        }
        await session.start()
        session.onTransition = nil
        await drain()
    }

    /// Lets the stream reader and the session's tasks run.
    func drain() async {
        for _ in 0..<20 { await Task.yield() }
        await session.settle()
        for _ in 0..<20 { await Task.yield() }
    }

    /// He talks for `frames` 256 ms frames, the words appearing as partials.
    func speak(_ text: String, frames: Int = 3) {
        recognizer.emit(.speechStarted)
        let words = text.split(separator: " ")
        for frame in 1...frames {
            clock.advance(by: 256)
            recognizer.emit(.activity(voiced: true, durationMs: 256))
            recognizer.emit(.partial(words.prefix(words.count * frame / frames).joined(separator: " ")))
        }
        recognizer.willHear(text)
    }

    /// Silence frames until `ms` have passed.
    func quiet(_ ms: Int) {
        var left = ms
        while left > 0 {
            let step = min(256, left)
            clock.advance(by: step)
            recognizer.emit(.activity(voiced: false, durationMs: step))
            left -= step
        }
    }

    func say(_ text: String) async {
        speak(text)
        quiet(1_536)
        await drain()
    }

    func receive(_ data: Data) async {
        transport.stream?.yield(data)
        await drain()
    }

    /// Playback reaches `utterance` at `ms` into it; the session's tick notices.
    func play(_ utterance: String?, ms: Int = 0) {
        audio.position = utterance.map { VoicePlaybackPosition(utteranceID: $0, playedMs: ms) }
        clock.advance(by: VoiceSession.tickMs)
    }
}

/// One scenario per behavior in docs/voice/CONTRACT.md "Phone behavior", driven through fakes and a fake clock.
@main
struct VoiceSessionTests {
    static let segments = VoiceDemoStream.segments
    static func event(_ json: String) -> Data { VoiceDemoStream.frame(type: 1, payload: Data(json.utf8)) }

    @MainActor static func main() async {
        await fullExchange()
        await bargeIn()
        await stopPhrases()
        await stopTheTask()
        await spokenSteer()
        await echoIsDropped()
        await interruptions()
        await serviceGoesAway()
        await feedback()
        await endpointAndReconnect()
        await slowMainActorKeepsEveryCaption()
        print("VoiceSession: ok")
    }

    /// Started, asked a question, heard the reply, back to listening.
    @MainActor static func speakingRig() async -> Rig {
        let rig = Rig()
        await rig.start()
        await rig.say("where did zade put the scroll handler")
        await rig.receive(segments.turnA)
        rig.play("u_ack1")
        rig.play("u_r1", ms: 500)
        return rig
    }

    @MainActor static func fullExchange() async {
        let rig = Rig()
        await rig.start()
        precondition(rig.recognizer.prepared && rig.progress.contains(0.5), "preparing shows download progress: \(rig.progress)")
        precondition(rig.session.state == .listening && rig.session.voiceSessionID == "vs_test")
        precondition(rig.transport.calls("create").count == 1 && rig.transport.streamCount == 1 && rig.audio.starts == 1)
        rig.speak("where did zade put the scroll handler")
        precondition(rig.session.state == .hearing(partial: "where did zade put the scroll handler"), "\(rig.session.state)")
        rig.quiet(512)
        precondition(rig.recognizer.finishes == 0, "600 ms is not up")
        rig.quiet(256)
        precondition(rig.recognizer.finishes == 1, "a finished sentence ends after 600 ms")
        await rig.drain()
        precondition(rig.chat.sends.count == 1 && rig.chat.sends[0].session == "vs_test")
        precondition(rig.chat.sends[0].text == "Where did Zayd put the scroll handler.", "vocabulary pass: \(rig.chat.sends[0].text)")
        precondition(rig.session.state == .waiting)
        await rig.receive(segments.turnA)
        precondition(rig.audio.begun == ["u_ack1", "u_r1"] && rig.audio.queuedBytes == 45_122, "turn_a's audio queued")
        rig.play("u_ack1")
        precondition(rig.session.state == .speaking(caption: "Checking that now.", utteranceID: "u_ack1"))
        rig.play("u_r1", ms: 500)
        precondition(rig.session.state == .speaking(caption: "I found it. It’s in the scroll handler — café test.", utteranceID: "u_r1"))
        rig.chat.runningTurnID = nil
        rig.play(nil)
        precondition(rig.session.state == .listening, "back to listening: \(rig.session.state)")
        precondition(rig.session.lastReply.map(\.utteranceID) == ["u_r1"], "the reply, not the ack, is kept for feedback")
    }

    @MainActor static func bargeIn() async {
        let rig = await speakingRig()
        rig.recognizer.emit(.speechStarted)
        rig.clock.advance(by: 256)
        rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        precondition(rig.audio.isMuted && rig.session.isMuted, "playback muted at once")
        precondition(rig.transport.calls("barge").isEmpty && rig.audio.drops == 0, "not confirmed yet")
        for _ in 0..<4 {
            rig.clock.advance(by: 256)
            rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        }
        await rig.drain()
        precondition(rig.transport.calls("barge") == [.init(name: "barge", args: ["u_r1", "500"])], "barge once: \(rig.transport.calls)")
        precondition(rig.audio.drops == 1 && !rig.audio.isMuted, "unplayed audio dropped, ready for what comes next")
        guard case .hearing = rig.session.state else { preconditionFailure("listening to him: \(rig.session.state)") }
        await rig.receive(segments.turnB)  // u_r2 and its audio come before `flushed`: dropped
        precondition(!rig.audio.begun.contains("u_r2") && rig.audio.queuedBytes == 0, "audio dropped until flushed")
        await rig.receive(event(#"{"type":"sentence_start","index":3,"utterance_id":"u_r3","turn_id":"turn_a","kind":"reply","spoken":"Okay."}"#)
                          + VoiceDemoStream.frame(type: 2, payload: Data(count: 480)))
        precondition(rig.audio.begun.last == "u_r3" && rig.audio.queuedBytes == 480, "audio after flushed plays")
        rig.recognizer.emit(.partial("use the staging database instead"))
        rig.recognizer.willHear("use the staging database instead")
        rig.quiet(1_536)
        await rig.drain()
        precondition(rig.chat.steers == ["Use the staging database instead."], "the barge's words steer the turn")
        precondition(rig.transport.calls("barge").count == 1, "still one barge")
    }

    @MainActor static func stopPhrases() async {
        let idle = Rig()
        await idle.start()
        await idle.say("stop")
        precondition(idle.chat.sends.isEmpty && idle.transport.calls("barge").isEmpty && idle.session.state == .listening,
                     "stop with nothing playing changes nothing")
        let rig = await speakingRig()
        rig.speak("stop", frames: 1)   // short: muted, not confirmed
        rig.quiet(1_536)
        await rig.drain()
        precondition(rig.audio.drops == 1 && rig.transport.calls("barge").count == 1, "the reply stops")
        precondition(rig.chat.sends.count == 1 && rig.chat.steers.isEmpty && rig.chat.stops == 0, "no turn, no steer, no stop")
        precondition(rig.session.state == .listening || rig.session.state == .waiting, "\(rig.session.state)")
        await rig.say("goodbye")
        precondition(rig.session.state == .idle && rig.audio.stops == 1 && !rig.recognizer.started, "goodbye ends voice mode")
        precondition(rig.transport.calls("delete").count == 1 && rig.chat.stops == 0, "the turn goes on")
    }

    @MainActor static func stopTheTask() async {
        let rig = Rig()
        await rig.start()
        rig.chat.runningTurnID = "turn_x"
        await rig.say("stop the task")
        precondition(rig.chat.stops == 1, "the existing stop")
        precondition(rig.chat.sends.isEmpty && rig.chat.steers.isEmpty && rig.session.state.isActive)
    }

    @MainActor static func spokenSteer() async {
        let rig = Rig()
        await rig.start()
        rig.chat.runningTurnID = "turn_x"
        await rig.say("use the staging database instead")
        precondition(rig.chat.steers == ["Use the staging database instead."] && rig.chat.sends.isEmpty)
        precondition(rig.transport.calls("attach") == [.init(name: "attach", args: ["turn_x"])], "the reply to it will be spoken")
        precondition(rig.session.state == .waiting, "\(rig.session.state)")
    }

    @MainActor static func echoIsDropped() async {
        let rig = await speakingRig()
        rig.speak("it's in the scroll handler café test", frames: 1)  // the phone hearing itself
        rig.quiet(1_536)
        await rig.drain()
        precondition(rig.chat.sends.count == 1 && rig.chat.steers.isEmpty, "echo never becomes a turn or a steer")
        precondition(rig.transport.calls("barge").isEmpty && !rig.audio.isMuted, "and the reply plays on")
        precondition(rig.session.state == .speaking(caption: "I found it. It’s in the scroll handler — café test.", utteranceID: "u_r1"))
    }

    @MainActor static func interruptions() async {
        let rig = Rig()
        await rig.start()
        rig.audio.onEvent?(.interruptionBegan)
        precondition(rig.session.state == .paused && rig.recognizer.resets == 1, "a call pauses voice mode")
        rig.speak("hello there")
        rig.quiet(1_536)
        await rig.drain()
        precondition(rig.recognizer.finishes == 0 && rig.chat.sends.isEmpty && rig.session.state == .paused, "nothing heard while paused")
        rig.audio.onEvent?(.interruptionEnded(shouldResume: true))
        precondition(rig.session.state == .listening && rig.audio.starts == 2, "it resumes listening")
        rig.appActive = false
        rig.audio.onEvent?(.interruptionBegan)
        rig.audio.onEvent?(.interruptionEnded(shouldResume: false))
        precondition(rig.session.state == .paused, "in the background without the hint it waits for the app")
        rig.session.appBecameActive()
        precondition(rig.session.state == .listening && rig.audio.starts == 3, "and resumes when the app is back")
        await rig.say("what time is it in Tokyo?")
        precondition(rig.chat.sends.count == 1, "and hears again")
    }

    @MainActor static func serviceGoesAway() async {
        let noMic = Rig()
        noMic.micAllowed = false
        await noMic.start()
        precondition(noMic.session.state == .failed(message: "Voice mode needs the microphone. Allow it in Settings > Privacy & Security > Microphone."))
        precondition(noMic.transport.calls.isEmpty && noMic.audio.starts == 0, "no voice session without the microphone")

        let down = Rig()
        down.transport.createError = APIError.http(503, "The speech service on the Mac is not running.")
        await down.start()
        precondition(down.session.state == .failed(message: "The speech service on the Mac is not running."))
        precondition(down.audio.starts == 0 && down.transport.streamCount == 0 && down.chat.sends.isEmpty)

        let rig = await speakingRig()
        await rig.receive(event(#"{"type":"end"}"#))
        precondition(rig.session.state == .idle && rig.audio.stops == 1 && !rig.recognizer.started, "voice mode ends cleanly")
        precondition(rig.session.notice?.contains("chat is unaffected") == true, "\(rig.session.notice ?? "")")
        precondition(rig.chat.stops == 0 && rig.chat.runningTurnID == "turn_a", "the running turn carries on as text")
        rig.recognizer.willHear("are you still there")
        rig.recognizer.emit(.final("are you still there"))
        await rig.drain()
        precondition(rig.chat.sends.count == 1 && rig.chat.steers.isEmpty, "nothing more goes to the chat from voice")

        let gone = Rig()
        await gone.start()
        gone.transport.stream?.finish(throwing: APIError.http(404, "unknown voice session"))
        await gone.drain()
        precondition(gone.session.state == .idle && gone.session.notice?.contains("closed the voice session") == true)
    }

    @MainActor static func feedback() async {
        let rig = await speakingRig()
        rig.session.feedback(.misheard)
        rig.session.repeatLast()
        await rig.drain()
        precondition(rig.transport.calls("feedback") == [.init(name: "feedback", args: ["misheard", "u_r1"]),
                                                         .init(name: "feedback", args: ["repeat", "u_r1"])], "\(rig.transport.calls)")
        precondition(rig.transport.calls("say") == [.init(name: "say", args: ["I found it. It’s in the scroll handler — café test.", "notice"])],
                     "say that again re-speaks the reply")
    }

    @MainActor static func endpointAndReconnect() async {
        let rig = Rig()
        await rig.start()
        rig.speak("check the logs and")
        rig.quiet(1_280)
        precondition(rig.recognizer.finishes == 0, "a trailing sentence waits")
        rig.quiet(256)
        precondition(rig.recognizer.finishes == 1, "1400 ms after it trails off")
        await rig.drain()
        rig.recognizer.emit(.speechStarted)
        for _ in 0..<117 {
            rig.clock.advance(by: 256)
            rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        }
        precondition(rig.recognizer.finishes == 1, "under 30 s")
        rig.clock.advance(by: 256)
        rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        precondition(rig.recognizer.finishes == 2, "30 s at most, even mid-word")
        await rig.drain()

        rig.transport.stream?.finish()  // the connection dropped without `end`
        await rig.drain()
        rig.clock.advance(by: 499)
        precondition(rig.transport.streamCount == 1)
        rig.clock.advance(by: 1)
        await rig.drain()
        precondition(rig.transport.streamCount == 2 && rig.session.state.isActive, "a new reader replaces the old one")
    }

    /// Playback is paced by the PCM it is given (24 kHz s16le: the ack is 300 ms, the reply 640 ms). Each piece's caption
    /// is a state of its own, in order, however late the main actor looks: here it looks once, 2 s later.
    @MainActor static func slowMainActorKeepsEveryCaption() async {
        let transport = FakeTransport(), recognizer = ScriptedVoiceRecognizer(), clock = ManualClock(), chat = FakeChat()
        let audio = DemoVoiceAudio(clock: clock, speed: 1)
        let session = VoiceSession(chat: chat, dependencies: VoiceSessionDependencies(
            transport: transport, audio: audio, recognizer: recognizer, clock: clock,
            textPass: { $0 }, appIsActive: { true }, requestMicrophone: { true }))
        var seen: [VoiceState] = []
        session.onTransition = { state in if seen.last != state { seen.append(state) } }
        await session.start()
        for _ in 0..<40 { await Task.yield() }
        transport.stream?.yield(segments.turnA)
        for _ in 0..<40 { await Task.yield() }
        clock.advance(by: 150)
        precondition(session.state == .speaking(caption: "Checking that now.", utteranceID: "u_ack1"), "the ack's caption is up while it plays: \(session.state)")
        clock.advance(by: 300)
        precondition(session.state == .speaking(caption: "I found it. It’s in the scroll handler — café test.", utteranceID: "u_r1"),
                     "the reply's caption is up while it plays: \(session.state)")
        clock.advance(by: 600)
        precondition(session.state == .listening, "and goes when its audio has finished: \(session.state)")

        // The same exchange again with one late look: no caption is skipped, and none is replaced early.
        seen = []
        transport.stream?.yield(segments.turnA)
        for _ in 0..<40 { await Task.yield() }
        clock.stall(by: 2_000)
        let captions = seen.compactMap { state -> String? in if case .speaking(_, let id) = state { return id } else { return nil } }
        precondition(captions == ["u_ack1", "u_r1"], "both captions shown in order after a late look: \(seen)")
        precondition(seen.last == .listening, "then listening: \(seen)")
        session.end()
        await session.settle()
    }
}
