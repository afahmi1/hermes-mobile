import Foundation

/// Voice mode with no microphone and no speaker, for the simulator and screen tests (`-HMDemo 1 -HMDemoVoice 1`
/// in Debug builds, see VoiceSessionFactory.swift): a scripted recognizer says two lines, the demo bridge answers
/// with the shared fixture's audio (VoiceDemoBridge.swift), and `DemoVoiceAudio` "plays" it silently in real time.
/// The client, the frame parser and the session are the real ones.
extension VoiceSession {
    static func demo(chat: VoiceChat, clock: VoiceClock? = nil, transport: VoiceTransport? = nil,
                     lines: [VoiceDemoScript.Line] = VoiceDemoScript.standard) -> VoiceSession {
        let clock = clock ?? SystemVoiceClock()
        let transport = transport ?? API.shared
        let recognizer = ScriptedVoiceRecognizer()
        recognizer.prepareDelayMs = 300  // long enough for a screen to show the download
        let script = VoiceDemoScript(recognizer: recognizer, clock: clock, lines: lines)
        var deps = VoiceSessionDependencies(transport: transport, audio: DemoVoiceAudio(clock: clock),
                                            recognizer: recognizer, clock: clock)
        deps.textPass = VoiceTextPass.make(vocabulary: nil)
        deps.onStart = { session in script.run(session) }
        return VoiceSession(chat: chat, dependencies: deps)
    }
}

/// Silent playback with real timing: queued PCM "plays" at 24 kHz on the session clock, so captions, the
/// played-ms count and barge-in behave as on a phone.
@MainActor
final class DemoVoiceAudio: VoiceAudio {
    var onSamples: (@Sendable ([Float]) -> Void)?
    var onEvent: ((VoiceAudioEvent) -> Void)?
    private(set) var isRunning = false
    var isMuted = false
    private let clock: VoiceClock
    private var ledger = VoicePlaybackLedger(sampleRate: 24_000)
    private var oddByte = false
    private var originMs = 0

    init(clock: VoiceClock) { self.clock = clock }

    func start(route: VoiceAudioRoute) throws {
        isRunning = true
        restartTimeline()
    }

    func stop() {
        isRunning = false
        ledger.clear()
    }

    func beginUtterance(_ id: String) {
        ledger.begin(id)
        oddByte = false
    }

    func enqueue(pcm: Data) {
        guard isRunning else { return }
        let bytes = pcm.count + (oddByte ? 1 : 0)
        oddByte = bytes % 2 == 1
        ledger.append(frames: bytes / 2, nowFrame: nowFrame)
    }

    func dropQueued() {
        ledger.clear()
        oddByte = false
        restartTimeline()
    }

    var position: VoicePlaybackPosition? { isRunning ? ledger.position(at: nowFrame) : nil }

    private var nowFrame: Int { (clock.nowMs - originMs) * 24 }
    private func restartTimeline() { originMs = clock.nowMs }
}

/// The demo's microphone: voice-activity frames every 256 ms, and a line said each time the session has been
/// listening for the line's `afterMs`. Lines run out and the demo just listens.
@MainActor
final class VoiceDemoScript {
    struct Line: Equatable, Sendable {
        var text: String
        var afterMs: Int
    }

    nonisolated static let standard = [
        Line(text: "Where is the bug in the scroll handler?", afterMs: 1_500),
        Line(text: "Can you also check the tests?", afterMs: 2_000),
    ]
    nonisolated static let frameMs = 256

    private let recognizer: ScriptedVoiceRecognizer
    private let clock: VoiceClock
    private var lines: [Line]
    private weak var session: VoiceSession?
    private var listeningSince: Int?
    private var speaking: (words: [Substring], frame: Int, frames: Int)?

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

    private func step() {
        guard let session, session.state.isActive else { return }
        if session.state == .paused { return schedule() }
        if var current = speaking {
            current.frame += 1
            if current.frame == 1 { recognizer.emit(.speechStarted) }
            recognizer.emit(.activity(voiced: true, durationMs: Self.frameMs))
            let shown = current.words.count * current.frame / current.frames
            recognizer.emit(.partial(current.words.prefix(shown).joined(separator: " ")))
            speaking = current.frame < current.frames ? current : nil
            return schedule()
        }
        recognizer.emit(.activity(voiced: false, durationMs: Self.frameMs))
        if session.state == .listening {
            let since = listeningSince ?? clock.nowMs
            listeningSince = since
            if let line = lines.first, clock.nowMs - since >= line.afterMs {
                lines.removeFirst()
                listeningSince = nil
                let words = line.text.split(separator: " ")
                speaking = (words, 0, max(2, words.count / 2))
                recognizer.willHear(line.text)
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
