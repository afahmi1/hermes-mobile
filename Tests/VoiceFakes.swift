import Foundation

// Fakes for the voice suites (Tests/run-swift.sh compiles this file into every Voice* suite): the bridge, the audio
// engine, the chat and the clock, and `Rig`, one session wired to them.

final class FakeTransport: VoiceTransport, @unchecked Sendable {
    struct Call: Equatable { var name: String; var args: [String] }
    private let lock = NSLock()
    private var log: [Call] = []
    private var streams: [AsyncThrowingStream<Data, Error>.Continuation] = []
    var createError: Error?
    /// What the Mac does before it answers a create: it can take its time, or never get to it.
    var creating: (@MainActor () async throws -> Void)?

    var calls: [Call] { lock.withLock { log } }
    func calls(_ name: String) -> [Call] { calls.filter { $0.name == name } }
    var stream: AsyncThrowingStream<Data, Error>.Continuation? { lock.withLock { streams.last } }
    var streamCount: Int { lock.withLock { streams.count } }
    private func note(_ name: String, _ args: [String?] = []) {
        lock.withLock { log.append(Call(name: name, args: args.map { $0 ?? "-" })) }
    }

    func createVoiceSession(voice: String?, tone: String?) async throws -> VoiceSessionInfo {
        note("create")
        if let creating { try await creating() }
        if let createError { throw createError }
        return VoiceSessionInfo(id: "vs_test", rate: 24_000, format: "s16le", channels: 1)
    }
    func voiceAudio(session: String) -> AsyncThrowingStream<Data, Error> {
        note("audio", [session])
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        lock.withLock { streams.append(continuation) }
        return stream
    }
    // On the main actor, where the session makes these calls: the log keeps the order they were made in. Off it, two calls
    // from two tasks could be noted either way round (VoiceMode's feedback scenario failed one run in ten).
    @MainActor func attachVoice(session: String, turnID: String) async throws { note("attach", [turnID]) }
    @MainActor func bargeVoice(session: String, utteranceID: String?, heardMs: Int?) async throws {
        note("barge", [utteranceID, heardMs.map(String.init)])
    }
    @MainActor func sayVoice(session: String, text: String, kind: VoiceSayKind) async throws { note("say", [text, kind.rawValue]) }
    @MainActor func voiceFeedback(session: String, signal: VoiceFeedbackSignal, utteranceID: String?, note text: String?) async throws {
        note("feedback", [signal.rawValue, utteranceID])
    }
    func deleteVoiceSession(session: String) async throws { note("delete", [session]) }
    /// Draft calls: recorded as they start. `draftError` makes the POST fail (409, a lost connection); `holdDrafts`
    /// keeps it waiting until `releaseDrafts()` or its task is cancelled, like a request that hangs.
    var draftError: Error?
    var holdDrafts = false
    private var held: [CheckedContinuation<Void, Never>] = []
    var draftsHeld: Int { lock.withLock { held.count } }
    func openVoiceDraft(session: String, draft: VoiceDraft) async throws {
        note("draft", [draft.id, draft.text, draft.profile, draft.session])
        if holdDrafts {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    // Cancelled before it waited: nothing would release it, so it doesn't wait.
                    let now = lock.withLock { () -> Bool in
                        if Task.isCancelled { return true }
                        held.append(continuation)
                        return false
                    }
                    if now { continuation.resume() }
                }
            } onCancel: { [self] in releaseDrafts() }
        }
        try Task.checkCancellation()
        if let draftError { throw draftError }
    }
    func cancelVoiceDraft(session: String, draftID: String) async throws { note("cancel", [draftID]) }
    func releaseDrafts() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in defer { held = [] }; return held }
        for continuation in waiting { continuation.resume() }
    }
}

@MainActor
final class FakeAudio: VoiceAudio {
    var onSamples: (@Sendable ([Float]) -> Void)?
    var onEvent: ((VoiceAudioEvent) -> Void)?
    var isRunning = false
    var starts = 0, stops = 0, drops = 0
    var position: VoicePlaybackPosition?
    var begun: [String] = []
    var queuedBytes = 0
    /// Every piece it was given to play, in order.
    private(set) var given: [Data] = []
    var startError: Error?
    /// False when the session's samples are handed in: the engine only plays.
    var capturesMicrophone = true
    /// On: what was queued counts as queued until `finishPlaying()`, as in a real player. Off, as before: only `position`.
    var holdsQueue = false
    var hasQueuedAudio: Bool { position != nil || (holdsQueue && queuedBytes > 0) }
    func finishPlaying() { queuedBytes = 0; position = nil }
    func start(route: VoiceAudioRoute) throws {
        if let startError { throw startError }
        starts += 1
        isRunning = true
    }
    func stop() { stops += 1; isRunning = false; position = nil }
    func beginUtterance(_ id: String) { begun.append(id) }
    func enqueue(pcm: Data) { queuedBytes += pcm.count; given.append(pcm) }
    func dropQueued() { drops += 1; position = nil; queuedBytes = 0 }
}

@MainActor
final class FakeChat: VoiceChat {
    var runningTurnID: String?
    var sends: [(text: String, session: String)] = []
    /// What the session knew about each voice turn's timing, in the order of `sends`.
    var timings: [VoiceSendTiming?] = []
    var steers: [String] = []
    /// The voice session each spoken steer named, so a steer whose turn ended can go as a voice turn.
    var steerSessions: [String?] = []
    var stops = 0
    var nextTurn = "turn_a"
    /// Where a draft goes: this chat on the Mac. Nil is a chat with no id there yet, or one that is busy.
    var draftChat: (profile: String, session: String)? = ("default", "chat_test")
    /// An approval or a question waits for him.
    var needsPerson = false
    /// The reply to his last message has words. The chat's own connection brings them, not the audio stream.
    var replyHasText = false
    var place: VoicePlace? = VoicePlace(bot: "default", session: "chat_test")
    var accepts = true
    /// What the Mac does before it takes a message: it can take its time, or never get to it. A throw is a send that failed,
    /// also one that was cancelled. `handedOver` has every message it was asked to take, `sends` only those it took.
    var taking: (@MainActor () async throws -> Void)?
    var handedOver: [String] = []
    func sendVoiceTurn(_ text: String, voiceSession: String, timing: VoiceSendTiming?) async -> Bool {
        guard accepts else { return false }
        handedOver.append(text)
        if let taking { do { try await taking() } catch { return false } }
        sends.append((text, voiceSession))
        timings.append(timing)
        runningTurnID = nextTurn
        return true
    }
    func steerSpoken(_ text: String, voiceSession: String?) async -> Bool {
        steers.append(text)
        steerSessions.append(voiceSession)
        return true
    }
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

/// Passes everything on to a scripted recognizer and keeps the samples it was fed, in order.
@MainActor
final class RecordingRecognizer: VoiceRecognizer {
    private let script: ScriptedVoiceRecognizer
    private nonisolated let lock = NSLock()
    private nonisolated(unsafe) var fed: [Float] = []
    init(_ script: ScriptedVoiceRecognizer) { self.script = script }
    var onEvent: ((VoiceRecognizerEvent) -> Void)? {
        get { script.onEvent }
        set { script.onEvent = newValue }
    }
    nonisolated var samples: [Float] { lock.withLock { fed } }
    nonisolated func feed(_ samples: [Float]) { lock.withLock { fed += samples } }
    func prepare(progress: @escaping @MainActor (Double) -> Void) async throws { try await script.prepare(progress: progress) }
    func start() { script.start() }
    func finishUtterance() { script.finishUtterance() }
    func reset() { script.reset() }
    func stop() { script.stop() }
}

/// A recognizer with a queue, as the device's has one: what it was given waits in it. It takes a block at a time, and tells
/// the words of a block before who talked in it. `finishUtterance()` and `reset()` wait behind all of it, `finishHeard()` does
/// not, and `forgetWaiting()` empties it. `said` is what can be heard, in milliseconds from the first sample.
@MainActor
final class QueuedRecognizer: VoiceRecognizer {
    private enum Command { case samples(Int), finish, reset }
    var onEvent: ((VoiceRecognizerEvent) -> Void)?
    private nonisolated let lock = NSLock()
    private nonisolated(unsafe) var queue: [Command] = []
    private var said: [(from: Int, to: Int, text: String)]
    private var finishNext = false, voiced = false, words = ""
    private var given = 0, finished = 0
    /// How far it has heard, in milliseconds.
    private(set) var heard = 0

    init(said: [(from: Int, to: Int, text: String)]) { self.said = said }
    func prepare(progress: @escaping @MainActor (Double) -> Void) async throws { progress(1) }
    func start() {}
    func stop() {}
    func reset() { lock.withLock { queue.append(.reset) } }
    nonisolated func feed(_ samples: [Float]) { lock.withLock { queue.append(.samples(samples.count)) } }
    func finishUtterance() { lock.withLock { queue.append(.finish) } }
    func finishHeard() { finishNext = true }
    func forgetWaiting() {
        given += waiting
        lock.withLock { queue.removeAll() }
        (heard, finishNext) = (given, false)
        forget()
    }

    /// How much was given to it and not heard yet, in milliseconds.
    var waiting: Int {
        lock.withLock { queue.reduce(0) { if case .samples(let count) = $1 { return $0 + count / 16 } else { return $0 } } }
    }

    /// He says something now: it is in the next samples that are given.
    func willBeSaid(_ text: String, ms: Int) { said.append((given + waiting, given + waiting + ms, text)) }

    /// Hears the next `ms`, or as much more as its next block is long. False when nothing waits.
    func work(ms: Int) -> Bool {
        let until = given + ms
        while given < until {
            guard let next = lock.withLock({ queue.isEmpty ? nil : queue.removeFirst() }) else { return false }
            if finishNext { finishNext = false; finish() }
            guard case .samples(let count) = next else {
                if case .finish = next { finish() } else { forget() }
                continue
            }
            given += count / 16
            let now = text(from: finished, to: given)
            if now != words { words = now; onEvent?(.partial(now)) }
            while given - heard >= 256 { frame() }
        }
        return true
    }

    private func frame() {
        heard += 256
        let now = said.contains { $0.from < heard && heard - 256 < $0.to }
        if now, !voiced { onEvent?(.speechStarted) }
        voiced = now
        onEvent?(.activity(voiced: now, durationMs: 256))
    }

    private func finish() {
        let all = text(from: finished, to: given)
        (finished, words) = (given, "")
        onEvent?(.final(all))
    }

    private func forget() { (finished, words, voiced) = (given, "", false) }

    private func text(from start: Int, to end: Int) -> String {
        said.flatMap { part -> [Substring] in
            let words = part.text.split(separator: " "), length = part.to - part.from
            func count(by ms: Int) -> Int { words.count * min(max(ms - part.from, 0), length) / length }
            return Array(words[count(by: start)..<count(by: end)])
        }.joined(separator: " ")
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
    let pace: VoiceReplyPace
    let talkMode: VoiceTalkMode
    let echoCancellation: Bool
    let endOfUtteranceAssist: Bool
    /// The bridge lists `voice_draft_v1`. Off by default: every older scenario runs exactly as before drafts.
    let drafts: Bool
    /// Counts what the session reports, as the device's diagnostics would (`diagnostics.flush` fills `report`).
    var report: [String: Any] = [:]
    lazy var diagnostics = VoiceDiagnostics { [unowned self] body in self.report = body }

    /// Set by `Rig.conversation`: Standby started this session, `input` is its microphone and `ears` keeps what reached
    /// the recognizer.
    private(set) var conversation: VoiceConversation?
    private(set) var input: AsyncStream<[Float]>.Continuation?
    /// The player of the "I heard you" sound, which began at the wake.
    let bell = FakeAudio()
    lazy var ears = RecordingRecognizer(recognizer)
    /// In place of the scripted one, for a scenario about the recognizer itself.
    private var ownRecognizer: VoiceRecognizer?

    /// A conversation from Standby. His talk-mode setting is Hold to talk, to show that it does not count here. `earcon`: that
    /// sound still plays when the session starts, until `bell.finishPlaying()`.
    static func conversation(earcon: Bool = false, phrases: [String] = ["Hey Prometheus"], pace: VoiceReplyPace = .default,
                             talkMode: VoiceTalkMode = .holdToTalk, recognizer: VoiceRecognizer? = nil) -> Rig {
        let rig = Rig(pace: pace, talkMode: talkMode)
        rig.ownRecognizer = recognizer
        let (audio, input) = AsyncStream.makeStream(of: [Float].self, bufferingPolicy: .unbounded)
        rig.input = input
        rig.conversation = VoiceConversation(StandbyConversationRequest(audio: audio, earcon: earcon), phrases: phrases)
        rig.bell.holdsQueue = true
        if earcon { rig.conversation?.sound = VoiceSound(VoiceEarcon.pcm, on: rig.bell, rig.clock) }
        rig.session.conversation = rig.conversation
        return rig
    }

    init(pace: VoiceReplyPace = .default, talkMode: VoiceTalkMode = .handsFree, echoCancellation: Bool = true,
         endOfUtteranceAssist: Bool = true, drafts: Bool = false) {
        self.pace = pace
        self.talkMode = talkMode
        self.echoCancellation = echoCancellation
        self.endOfUtteranceAssist = endOfUtteranceAssist
        self.drafts = drafts
    }

    lazy var session = VoiceSession(chat: chat, dependencies: VoiceSessionDependencies(
        transport: transport, audio: audio, recognizer: ownRecognizer ?? ears, clock: clock, diagnostics: diagnostics,
        textPass: { VoiceTextPass.apply($0, personalWords: ["Zayd"]) },
        appIsActive: { [unowned self] in self.appActive },
        requestMicrophone: { [unowned self] in self.micAllowed }, replyPace: pace, talkMode: talkMode,
        echoCancellation: echoCancellation, endOfUtteranceAssist: endOfUtteranceAssist, drafts: drafts))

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

    /// `drain`, then every draft call started so far has ended (the session itself never waits for these).
    func drainDrafts() async {
        await drain()
        await session.settleDrafts()
        await drain()
    }

    /// The draft calls the bridge got, in order: `draft <id>` for a POST and `cancel <id>` for a DELETE.
    var draftCalls: [String] {
        transport.calls.filter { ["draft", "cancel"].contains($0.name) }.map { $0.name + " " + $0.args[0] }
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
        quiet(VoiceEndpointing.holdMs(for: text, pace: pace))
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

extension StandbyAudioEvent {
    /// iOS's old notification with nothing in it. A twin of iOS 27 is `.interruption(StandbyNotice(kind: .inactive, source: .system))`.
    static let interruptionBegan = Self.interruption(StandbyNotice(kind: .began))
    static let interruptionEnded = Self.interruption(StandbyNotice(kind: .ended))
}
