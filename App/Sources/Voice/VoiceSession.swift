import Foundation
import Observation
#if canImport(ZoneCoreVoice)
import ZoneCoreVoice
#endif

/// Voice mode inside one chat (docs/voice/CONTRACT.md "Phone behavior"). It listens on the phone, decides when he
/// has stopped talking, turns the words into a stop, a steer or a new voice turn through the chat, and plays what
/// the bridge speaks back, with barge-in. Everything it touches is injected (`VoiceSessionDependencies`), so the
/// tests drive it with fakes and a fake clock. The playback half is in VoiceSessionPlayback.swift.
@MainActor @Observable
final class VoiceSession {
    static let tickMs = 100

    /// Read by the screens. Set only by the session.
    var state: VoiceState = .idle {
        didSet { onTransition?(state) }
    }
    /// Called synchronously with every new state, in order, none dropped (a repeat of the same value included).
    @ObservationIgnored var onTransition: ((VoiceState) -> Void)?
    /// A plain sentence about the last thing that went wrong or ended voice mode.
    var notice: String?
    var voiceSessionID: String?
    /// The latest spoken reply, sentence by sentence, for the "sounded wrong" and "say that again" controls.
    var lastReply: [VoiceSpokenSentence] = []
    /// Playback is silenced while barge-in waits to tell speech from a cough.
    var isMuted = false

    @ObservationIgnored let chat: VoiceChat
    @ObservationIgnored let deps: VoiceSessionDependencies
    @ObservationIgnored var gate = VoiceBargeGate()
    @ObservationIgnored var tracker = VoiceEndpointTracker()
    @ObservationIgnored var memory = VoiceSpokenMemory()
    @ObservationIgnored var parser = VoiceFrameParser()
    @ObservationIgnored var partial = ""
    @ObservationIgnored var utteranceStartMs = 0
    @ObservationIgnored var awaitingFinal = false
    /// After a barge or a stop: audio and sentences are ignored until the bridge says `flushed`.
    @ObservationIgnored var dropUntilFlushed = false
    @ObservationIgnored var sentences: [String: VoiceSpokenSentence] = [:]
    @ObservationIgnored var playingUtterance: String?
    /// What a `VoicePlaybackReporting` player last said is playing. Unused with a player that is only polled.
    @ObservationIgnored var reported: VoicePlaybackPosition?
    @ObservationIgnored var attachedTurn: String?
    @ObservationIgnored var endedTurns: Set<String> = []
    @ObservationIgnored var heldSince: Date?
    @ObservationIgnored var streamTask: Task<Void, Never>?
    @ObservationIgnored var tickTimer: VoiceTimer?
    @ObservationIgnored var inFlight: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var reconnects = 0

    init(chat: VoiceChat, dependencies: VoiceSessionDependencies) {
        self.chat = chat
        self.deps = dependencies
    }

    var now: Int { deps.clock.nowMs }
    var reportsPlayback: Bool { deps.audio is VoicePlaybackReporting }
    /// Where playback is, as the session sees it: the player's own report in order, or its position right now.
    var playbackPosition: VoicePlaybackPosition? { reportsPlayback ? reported : deps.audio.position }

    // MARK: start and end

    /// Prepares the models, opens a voice session on the bridge and starts listening.
    func start() async {
        guard !state.isActive else { return }
        notice = nil
        state = .preparing(progress: 0)
        deps.recognizer.onEvent = { [weak self] event in self?.handle(event) }
        deps.audio.onEvent = { [weak self] event in self?.handle(event) }
        (deps.audio as? VoicePlaybackReporting)?.onPlayback = { [weak self] position in self?.playbackChanged(position) }
        do {
            try await deps.recognizer.prepare { [weak self] fraction in
                guard let self, case .preparing = self.state else { return }
                self.state = .preparing(progress: fraction)
            }
        } catch {
            return fail("The speech models could not load: \(error.localizedDescription)")
        }
        guard case .preparing = state else { return }  // ended while preparing
        guard await deps.requestMicrophone() else {
            return fail("Voice mode needs the microphone. Allow it in Settings > Privacy & Security > Microphone.")
        }
        let info: VoiceSessionInfo
        do {
            info = try await deps.transport.createVoiceSession(voice: nil, tone: nil)
        } catch APIError.http(503, let message) {
            return fail(message.isEmpty ? "The speech service on the Mac is not running." : message)
        } catch {
            return fail("Voice mode could not start: \(error.localizedDescription)")
        }
        voiceSessionID = info.id
        let recognizer = deps.recognizer
        deps.audio.onSamples = { samples in recognizer.feed(samples) }
        do {
            try deps.audio.start(route: deps.route)
        } catch {
            fail("The microphone could not start: \(error.localizedDescription)")
            return forget(info.id)
        }
        recognizer.start()
        openStream()
        state = .listening
        scheduleTick()
        // Started during a running turn: speak the rest of its reply.
        if let turn = chat.runningTurnID { attach(turn) }
        deps.onStart?(self)
    }

    /// Ends voice mode (the end control, a goodbye). The chat and any running turn carry on.
    func end(notice: String? = nil) {
        guard state.isActive || voiceSessionID != nil else { return }
        let id = voiceSessionID
        shutDown(state: .idle, notice: notice)
        if let id { forget(id) }
    }

    func fail(_ message: String) {
        shutDown(state: .failed(message: message), notice: message)
    }

    /// Stops everything local. Never touches the chat: a running turn and text chat go on as before.
    func shutDown(state final: VoiceState, notice: String?) {
        streamTask?.cancel()
        streamTask = nil
        tickTimer?.cancel()
        tickTimer = nil
        deps.recognizer.stop()
        deps.audio.onSamples = nil
        if deps.audio.isRunning { deps.audio.stop() }
        isMuted = false
        voiceSessionID = nil
        attachedTurn = nil
        tracker.reset()
        gate.rearm()
        memory.reset()
        parser.reset()
        partial = ""
        awaitingFinal = false
        dropUntilFlushed = false
        playingUtterance = nil
        reported = nil
        heldSince = nil
        state = final
        if let notice { self.notice = notice }
    }

    /// Deletes the voice session on the bridge, best effort.
    func forget(_ id: String) {
        run { [transport = deps.transport] in try? await transport.deleteVoiceSession(session: id) }
    }

    /// Runs async work the tests can wait for (`settle()`).
    func run(_ work: @escaping @MainActor () async -> Void) {
        let key = UUID()
        inFlight[key] = Task { @MainActor [weak self] in
            await work()
            self?.inFlight[key] = nil
        }
    }

    /// Waits until no work started by the session is left.
    func settle() async {
        while let task = inFlight.values.first { await task.value }
    }

    // MARK: listening

    func handle(_ event: VoiceRecognizerEvent) {
        guard state.isActive, heldSince == nil else { return }
        switch event {
        case .speechStarted:
            if !tracker.isHearing { utteranceStartMs = now; partial = "" }
            tracker.voice(at: now)
        case .activity(let voiced, let ms):
            if voiced { tracker.voice(at: now) }
            apply(gate.frame(voiced: voiced, durationMs: ms, playing: deps.audio.position != nil, nowMs: now))
            if voiced, !isMuted, deps.audio.position == nil, !awaitingFinal { state = .hearing(partial: partial) }
            checkEndpoint()
        case .partial(let text):
            guard tracker.isHearing else { return }
            partial = text
            if case .speaking = state, isMuted || deps.audio.position != nil { return }
            state = .hearing(partial: text)
        case .final(let text):
            awaitingFinal = false
            finished(text)
        case .failed(let message):
            let id = voiceSessionID
            fail(message)
            if let id { forget(id) }
        }
    }

    func checkEndpoint() {
        guard tracker.isHearing, !awaitingFinal, tracker.hasEnded(at: now, transcript: partial) else { return }
        awaitingFinal = true
        tracker.reset()
        deps.recognizer.finishUtterance()
    }

    /// A finished utterance: the vocabulary pass, the echo guard, then what the words become.
    func finished(_ raw: String) {
        let text = deps.textPass(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        partial = ""
        let spoken = memory.text(forUtteranceStartingAt: utteranceStartMs)
        if VoiceEchoGuard.isEcho(text, spoken: spoken) {
            // The phone heard itself: drop it, and let a reply muted by it be heard again.
            if isMuted, !gate.tripped { setMuted(false); gate.rearm() }
            return settleState()
        }
        let intent = VoiceIntent.classify(text, turnRunning: chat.runningTurnID != nil)
        switch intent {
        case .ignore:
            if isMuted, !gate.tripped { setMuted(false); gate.rearm() }
            settleState()
        case .stopSpeaking:
            stopSpeaking()
            state = .listening
        case .endVoice:
            stopSpeaking()
            end()
        case .stopTask:
            stopSpeaking()
            state = .listening
            run { [chat] in await chat.stopTurn() }
        case .steer(let words):
            state = .sending(text: words)
            if let turn = chat.runningTurnID, turn != attachedTurn { attach(turn) }
            run { [weak self, chat] in
                let sent = await chat.steerSpoken(words)
                guard let self, case .sending = self.state else { return }
                if !sent { self.notice = "That didn’t reach the running reply. It’s still in the chat to retry." }
                self.settleState()
            }
        case .newTurn(let words):
            guard let id = voiceSessionID else { return }
            state = .sending(text: words)
            run { [weak self, chat] in
                let sent = await chat.sendVoiceTurn(words, voiceSession: id)
                guard let self, case .sending = self.state else { return }
                if !sent { self.notice = "That didn’t send. Your words are in the chat." }
                self.settleState()
            }
        }
    }

    /// Back to the state that fits what is happening now.
    func settleState() {
        guard state.isActive, heldSince == nil else { return }
        if let position = playbackPosition, let sentence = sentences[position.utteranceID] {
            state = .speaking(caption: sentence.text, utteranceID: sentence.utteranceID)
        } else if let turn = chat.runningTurnID, !endedTurns.contains(turn) {
            state = .waiting
        } else {
            state = .listening
        }
    }

    func attach(_ turn: String) {
        guard let id = voiceSessionID else { return }
        attachedTurn = turn
        run { [transport = deps.transport] in try? await transport.attachVoice(session: id, turnID: turn) }
    }
}
