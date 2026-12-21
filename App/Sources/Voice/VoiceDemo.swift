import Foundation

/// Voice mode with no microphone and no speaker, for the simulator and screen tests (`-HMDemo 1 -HMDemoVoice 1`
/// in Debug builds, see VoiceSessionFactory.swift): a scripted recognizer says two lines, the demo bridge answers
/// with the shared fixture's audio (VoiceDemoBridge.swift), and `DemoVoiceAudio` "plays" it silently, paced by its samples.
/// The client, the frame parser and the session are the real ones.
extension VoiceSession {
    static func demo(chat: VoiceChat, clock: VoiceClock? = nil, transport: VoiceTransport? = nil,
                     lines: [VoiceDemoScript.Line] = VoiceDemoScript.standard,
                     playbackSpeed: Int = 1, playbackSlowdown: Int = 1, replyPace: VoiceReplyPace = .default,
                     talkMode: VoiceTalkMode = .handsFree, endOfUtteranceAssist: Bool = true,
                     drafts: Bool = false) -> VoiceSession {
        let clock = clock ?? SystemVoiceClock()
        let transport = transport ?? API.shared
        let recognizer = ScriptedVoiceRecognizer()
        recognizer.prepareDelayMs = 300  // long enough for a screen to show the download
        let script = VoiceDemoScript(recognizer: recognizer, clock: clock, lines: lines)
        var deps = VoiceSessionDependencies(transport: transport,
                                            audio: DemoVoiceAudio(clock: clock, speed: playbackSpeed, slowdown: playbackSlowdown),
                                            recognizer: recognizer, clock: clock, replyPace: replyPace, talkMode: talkMode,
                                            endOfUtteranceAssist: endOfUtteranceAssist, drafts: drafts)
        deps.textPass = VoiceTextPass.make(vocabulary: nil)
        deps.onStart = { session in script.run(session) }
        return VoiceSession(chat: chat, dependencies: deps)
    }
}

/// Silent playback paced like a speaker: queued PCM (24 kHz s16le mono) "plays" over time on the session clock, a
/// piece taking as long as its samples last divided by `speed` (1 is real time; tests use 20 to stay fast) and times
/// `slowdown` (UI tests use 4, so a short caption stays up long enough to be seen). It
/// reports each piece's start and the queue running dry at the moment they come due, in order, so the session
/// shows every caption even when the main actor is late. Barge-in and played-ms behave as on a phone.
@MainActor
final class DemoVoiceAudio: VoiceAudio, VoicePlaybackReporting {
    var onSamples: (@Sendable ([Float]) -> Void)?
    var onEvent: ((VoiceAudioEvent) -> Void)?
    var onPlayback: ((VoicePlaybackPosition?) -> Void)?
    private(set) var isRunning = false
    private let clock: VoiceClock
    private let speed: Int
    private let slowdown: Int
    private var ledger = VoicePlaybackLedger(sampleRate: 24_000)
    private var oddByte = false
    private var originMs = 0
    private var epoch = 0
    private var lastReported: VoicePlaybackPosition?

    init(clock: VoiceClock, speed: Int = 1, slowdown: Int = 1) {
        self.clock = clock
        self.speed = max(1, speed)
        self.slowdown = max(1, slowdown)
    }

    func start(route: VoiceAudioRoute) throws {
        isRunning = true
        restartTimeline()
    }

    func stop() {
        isRunning = false
        ledger.clear()
        epoch += 1
        lastReported = nil
    }

    func beginUtterance(_ id: String) {
        ledger.begin(id)
        oddByte = false
    }

    func enqueue(pcm: Data) {
        guard isRunning else { return }
        let bytes = pcm.count + (oddByte ? 1 : 0)
        oddByte = bytes % 2 == 1
        let frames = bytes / 2
        guard frames > 0 else { return }
        let start = ledger.append(frames: frames, nowFrame: nowFrame)
        report(at: start)
        report(at: start + frames)
    }

    func dropQueued() {
        ledger.clear()
        oddByte = false
        epoch += 1
        lastReported = nil
        restartTimeline()
    }

    var position: VoicePlaybackPosition? { isRunning ? ledger.position(at: nowFrame) : nil }

    /// Frames of the player's timeline that have played: 24 per millisecond, `speed` times faster, `slowdown` slower.
    private var nowFrame: Int { (clock.nowMs - originMs) * 24 * speed / slowdown }
    private func restartTimeline() { originMs = clock.nowMs }

    /// Says what is playing at `frame` when the clock gets there (at once if it already has).
    private func report(at frame: Int) {
        let due = originMs + frame * slowdown / (24 * speed)
        let token = epoch
        clock.schedule(afterMs: max(0, due - clock.nowMs)) { [weak self] in
            guard let self, self.epoch == token, self.isRunning else { return }
            let position = self.ledger.position(at: frame)
            guard position != self.lastReported else { return }
            self.lastReported = position
            self.onPlayback?(position)
        }
    }
}

/// The demo's microphone: voice-activity frames every 256 ms, and a line said each time the session has been
/// listening for the line's `afterMs`. Lines run out and the demo just listens.
@MainActor
final class VoiceDemoScript {
    struct Line: Equatable, Sendable {
        var text: String
        var afterMs: Int
        /// Said over the reply, `afterMs` into it (barge-in), instead of `afterMs` into listening.
        var overReply = false
        var pauseAfterFrame: Int? = nil
        var pauseFrames = 0
    }

    nonisolated static let standard = [
        Line(text: "Where is the bug in the scroll handler?", afterMs: 1_500),
        Line(text: "Can you also check the tests?", afterMs: 2_000),
    ]
    /// The first line, then words said over the reply (`-HMDemoVoiceBarge 1`).
    nonisolated static let barge = [
        Line(text: "Where is the bug in the scroll handler?", afterMs: 1_500),
        Line(text: "Wait, use the staging database instead.", afterMs: 1_250, overReply: true),
    ]
    nonisolated static let naturalPause = [
        Line(text: "Check the logs and look for warnings.", afterMs: 1_000, pauseAfterFrame: 2, pauseFrames: 6),
    ]
    nonisolated static let sendNow = [
        Line(text: "Check the logs and look for warnings.", afterMs: 1_000, pauseAfterFrame: 2, pauseFrames: 11),
    ]
    /// A pause after words that read complete ("Check the logs today"), 1280 ms: shorter than the Patient hold of
    /// 1800 ms the tests run it at, longer than the 1200 ms floor. Only the recognizer's end-of-utterance can end
    /// the turn inside it; without it the hold restarts when the words go on and the whole line is one message.
    nonisolated static let endOfUtterance = [
        Line(text: "Check the logs today and look for warnings.", afterMs: 1_000, pauseAfterFrame: 2, pauseFrames: 5),
    ]
    /// Drafts (`-HMDemoVoiceScenario draft-resume`): two silent frames after words that read complete ("Check the logs
    /// today"), so the next voiced frame comes 768 ms after the last: past the 350 ms that sends a draft, short of the
    /// Natural floor (950 ms) and hold. The draft of the first part is cancelled when he goes on, and the whole line
    /// goes as one message.
    nonisolated static let draftResumed = [
        Line(text: "Check the logs today and look for warnings.", afterMs: 1_000, pauseAfterFrame: 2, pauseFrames: 2),
    ]
    nonisolated static let holdToTalk = [Line(text: "Check the microphone.", afterMs: 256)]
    nonisolated static let frameMs = 256

    private let recognizer: ScriptedVoiceRecognizer
    private let clock: VoiceClock
    private var lines: [Line]
    private weak var session: VoiceSession?
    private var listeningSince: Int?
    private struct Speech {
        let line: Line
        let words: [Substring]
        let frames: Int
        var frame = 0
        var pauseLeft: Int
    }
    private var speaking: Speech?
    private var lastHoldStart: Int?
    /// The utterance that last had voice, and the one the model last called finished. Like FluidAudio's, the demo's
    /// model says "finished" once per utterance: a pause he talks through uses it up.
    private var voicedIn: Int?
    private var signalledIn: Int?
    /// Utterances are counted by the recognizer's finishes and resets, which is when the real one starts over.
    private var utterance: Int { recognizer.finishes + recognizer.resets }

    init(recognizer: ScriptedVoiceRecognizer, clock: VoiceClock, lines: [Line]) {
        self.recognizer = recognizer
        self.clock = clock
        self.lines = lines
    }

    func run(_ session: VoiceSession) {
        self.session = session
        listeningSince = nil
        step()
    }

    /// A voiced frame, as the models would report it.
    private func voiced() {
        voicedIn = utterance
        recognizer.emit(.activity(voiced: true, durationMs: Self.frameMs))
    }

    /// A silent frame. The first one after voice is followed by the model's end-of-utterance: the real model's
    /// came about 170 to 540 ms after synthetic speech stopped (docs/voice/app.md), and a frame is 256 ms.
    private func silent() {
        recognizer.emit(.activity(voiced: false, durationMs: Self.frameMs))
        guard voicedIn == utterance, signalledIn != utterance else { return }
        signalledIn = utterance
        recognizer.emit(.endOfUtterance)
    }

    private func step() {
        guard let session, session.state.isActive else { return }
        if session.state == .paused { return schedule() }
        if session.talkMode == .holdToTalk {
            guard session.isHoldingToTalk else {
                speaking = nil
                listeningSince = nil
                return schedule()
            }
            if lastHoldStart != session.utteranceStartMs {
                speaking = nil
                listeningSince = session.utteranceStartMs
                lastHoldStart = session.utteranceStartMs
            }
        }
        if var current = speaking {
            guard current.frame == 0 || session.tracker.isHearing else {
                speaking = nil  // The user tapped Send now or released the hold mid-line.
                return schedule()
            }
            if current.frame == current.line.pauseAfterFrame, current.pauseLeft > 0 {
                current.pauseLeft -= 1
                speaking = current
                silent()
                return schedule()
            }
            current.frame += 1
            if current.frame == 1 { recognizer.emit(.speechStarted) }
            voiced()
            let shown = current.words.count * current.frame / current.frames
            let words = current.words.prefix(shown).joined(separator: " ")
            recognizer.willHear(words)
            recognizer.emit(.partial(words))
            speaking = current.frame < current.frames ? current : nil
            return schedule()
        }
        silent()
        let speakingReply: Bool
        if case .speaking(_, let id) = session.state { speakingReply = session.sentences[id]?.kind == "reply" }
        else { speakingReply = false }
        if let next = lines.first, next.overReply ? speakingReply
            : session.talkMode == .holdToTalk ? session.isHoldingToTalk : session.state == .listening {
            let since = listeningSince ?? clock.nowMs
            listeningSince = since
            if let line = lines.first, clock.nowMs - since >= line.afterMs {
                lines.removeFirst()
                listeningSince = nil
                let words = line.text.split(separator: " ")
                speaking = Speech(line: line, words: words, frames: max(2, words.count / 2), pauseLeft: line.pauseFrames)
            }
        } else {
            listeningSince = nil
        }
        schedule()
    }

    private func schedule() {
        clock.schedule(afterMs: Self.frameMs) { [weak self] in self?.step() }
    }
}
