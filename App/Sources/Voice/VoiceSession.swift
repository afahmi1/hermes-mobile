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
    /// Voice this soon after the end-of-utterance rule ended a turn counts as "he was not done" (diagnostics only).
    static let resumedWindowMs = 2_000

    /// Read by the screens. Set only by the session.
    var state: VoiceState = .idle {
        didSet { onTransition?(state) }
    }
    /// Called synchronously with every new state, in order, none dropped (a repeat of the same value included).
    @ObservationIgnored var onTransition: ((VoiceState) -> Void)?
    /// A plain sentence about the last thing that went wrong or ended voice mode.
    var notice: String?
    /// What kind of problem stopped voice mode, when one did (cleared on the next start).
    var failure: VoiceFailure?
    var voiceSessionID: String?
    /// The latest spoken reply, sentence by sentence, for the "sounded wrong" and "say that again" controls.
    var lastReply: [VoiceSpokenSentence] = []
    /// He turned the microphone off: nothing he says is heard; replies still play.
    var micMuted = false
    /// The microphone's level for the meter, 0...1, updated on the tick (10 times a second at most). Only the meter
    /// should read it, so a level change redraws nothing else.
    var inputLevel = 0.0
    /// Published once per pause or change in endpoint shape, never on animation ticks.
    var silenceHold: VoiceSilenceHold?
    var isHoldingToTalk = false
    var awaitingFinal = false

    @ObservationIgnored let chat: VoiceChat
    @ObservationIgnored let deps: VoiceSessionDependencies
    /// Set before `start` when Standby started this session (docs/voice/STANDBY.md, section 8); nil in every other one.
    /// It is hands-free, its audio is handed in, and it ends by itself.
    @ObservationIgnored var conversation: VoiceConversation? {
        didSet { deps.audio.capturesMicrophone = conversation == nil }
    }
    @ObservationIgnored var gate = VoiceBargeGate()
    @ObservationIgnored var tracker: VoiceEndpointTracker
    @ObservationIgnored var memory = VoiceSpokenMemory()
    @ObservationIgnored var parser = VoiceFrameParser()
    @ObservationIgnored var partial = ""
    @ObservationIgnored var utteranceStartMs = 0
    @ObservationIgnored var submittedPartial = ""
    /// What the endpoint noted when it asked the recognizer for a final, kept until that final arrives.
    @ObservationIgnored var ending: VoiceUtteranceEnd?
    /// When the end-of-utterance rule last ended a turn whose words went out, until the next voice is heard.
    @ObservationIgnored var endedEarlyAtMs: Int?
    @ObservationIgnored var captureLatch: VoiceCaptureLatch?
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
    @ObservationIgnored var audioTurnID: String?
    @ObservationIgnored var standaloneAudioTimer: VoiceTimer?
    @ObservationIgnored var tickTimer: VoiceTimer?
    @ObservationIgnored var inFlight: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var reconnects = 0
    /// Collects the microphone's loudness on the audio thread; the tick turns it into `inputLevel`.
    @ObservationIgnored let levelMeter = VoiceLevelMeter()
    /// A stand-in level from voice activity, for a recognizer with no samples behind it (the simulator demo).
    @ObservationIgnored var activityLevel = 0.0
    /// The draft open on the bridge for the words so far (contract v1.4, "Drafts"), until a send confirms it or it is
    /// cancelled. `draftRefused`: its POST failed, so it is no draft at all. The rule is the drafts extension below.
    @ObservationIgnored var openDraft: VoiceDraft?
    @ObservationIgnored var draftRefused = false
    @ObservationIgnored var draftPost: Task<Void, Never>?
    @ObservationIgnored var draftTimer: VoiceTimer?
    /// Draft calls run outside `inFlight`: the session never waits on one, so a draft cannot hold back a send.
    @ObservationIgnored var draftCalls: [UUID: Task<Void, Never>] = [:]

    init(chat: VoiceChat, dependencies: VoiceSessionDependencies) {
        self.chat = chat
        self.deps = dependencies
        self.tracker = VoiceEndpointTracker(pace: dependencies.replyPace)
    }

    var now: Int { deps.clock.nowMs }
    /// When the audio the recognizer reports on now was recorded: now, except while a conversation catches up.
    var heardNow: Int { now - (conversation?.lagMs ?? 0) }
    var talkMode: VoiceTalkMode { conversation == nil ? deps.talkMode : .handsFree }
    var echoCancellation: Bool { conversation == nil && deps.echoCancellation && deps.audio.allowsEchoCancellation }
    var reportsPlayback: Bool { deps.audio is VoicePlaybackReporting }
    /// Where playback is, as the session sees it: the player's own report in order, or its position right now.
    var playbackPosition: VoicePlaybackPosition? { reportsPlayback ? reported : deps.audio.position }

    // MARK: start and end

    /// Prepares the models, opens a voice session on the bridge and starts listening.
    func start() async {
        guard !state.isActive else { return }
        deps.diagnostics?.reset()
        notice = nil
        failure = nil
        conversation?.startedMs = now
        state = .preparing(progress: 0)
        deps.recognizer.onEvent = { [weak self] event in self?.handle(event) }
        deps.audio.onEvent = { [weak self] event in self?.handle(event) }
        (deps.audio as? VoicePlaybackReporting)?.onPlayback = { [weak self] position in self?.playbackChanged(position) }
        // The microphone first: a no costs nothing, while the models can be a long download.
        let microphoneAllowed = await deps.requestMicrophone()
        guard case .preparing = state else { return }  // ended while iOS asked
        guard microphoneAllowed else {
            return fail("Voice mode needs the microphone. Allow it in Settings > Privacy & Security > Microphone.", .microphone)
        }
        do {
            try await deps.recognizer.prepare { [weak self] fraction in
                guard let self, case .preparing = self.state else { return }
                self.state = .preparing(progress: fraction)
            }
        } catch {
            guard case .preparing = state else { return }  // ended (a cancelled download) while preparing
            return fail("The speech models could not load: \(error.localizedDescription)", .models)
        }
        guard case .preparing = state else { return }  // ended while preparing
        let info: VoiceSessionInfo
        do {
            info = try await openVoiceSession()
        } catch APIError.http(503, let message) {
            guard case .preparing = state else { return }
            return fail(message.isEmpty ? "The speech service on the Mac is not running." : message, .speechService)
        } catch {
            guard case .preparing = state else { return }
            return fail("Voice mode could not start: \(error.localizedDescription)")
        }
        guard case .preparing = state else { return forget(info.id) }  // ended while the bridge answered
        if let sound = conversation?.sound {
            // What the microphone heard meanwhile waits in the stream, his words included, and all of it is read afterwards.
            await sound.toEnd { if case .preparing = state { true } else { false } }
            guard case .preparing = state else { return forget(info.id) }
        }
        voiceSessionID = info.id
        if talkMode == .handsFree { connectMicrophone() }
        do {
            try deps.audio.start(route: deps.route)
        } catch {
            deps.diagnostics?.problem(.audioStart)
            fail("The microphone could not start: \(error.localizedDescription)")
            return forget(info.id)
        }
        deps.recognizer.start()
        // Read from here on, from the first sample: the recognizer runs and the "I heard you" sound is over.
        conversation?.audio.begin { [weak self] in self?.end(why: .interrupted) }
        openStream()
        state = .listening
        conversation?.quietSinceMs = now
        scheduleTick()
        // Started during a running turn: speak the rest of its reply.
        if let turn = chat.runningTurnID { attach(turn) }
        deps.onStart?(self)
    }

    /// Ends voice mode (the end control, a goodbye). The chat and any running turn carry on. `why` is for whoever
    /// started a conversation from Standby.
    func end(notice: String? = nil, why: StandbyConversationResult.Why = .user) {
        guard state.isActive || voiceSessionID != nil else { return }
        conversation?.why = conversation?.why ?? why
        let id = voiceSessionID
        shutDown(state: .idle, notice: notice)
        if let id { forget(id) }
    }

    func fail(_ message: String, _ kind: VoiceFailure = .other) {
        failure = kind
        shutDown(state: .failed(message: message), notice: message)
    }

    /// Stops everything local. Never touches the chat: a running turn and text chat go on as before.
    /// The notice is set before the final state, so whoever watches `onTransition` reads it with the state.
    func shutDown(state final: VoiceState, notice: String?) {
        // His words go nowhere now: the Mac drops the draft of them (needs the voice session id, cleared below).
        cancelDraft()
        streamTask?.cancel()
        streamTask = nil
        resetAudioBoundary()
        tickTimer?.cancel()
        tickTimer = nil
        disconnectMicrophone()
        conversation?.audio.stop()
        deps.recognizer.stop()
        // `start` can activate the audio session before throwing; an interruption can also leave it held.
        if voiceSessionID != nil { deps.diagnostics?.flush(ended: true) }
        if voiceSessionID != nil { deps.audio.stop() }
        if let conversation, let started = conversation.startedMs { conversation.seconds = Double(now - started) / 1_000 }
        micMuted = false
        isHoldingToTalk = false
        inputLevel = 0
        activityLevel = 0
        voiceSessionID = nil
        attachedTurn = nil
        resetEndpoint()
        gate.rearm()
        memory.reset()
        parser.reset()
        partial = ""
        awaitingFinal = false
        submittedPartial = ""
        ending = nil
        endedEarlyAtMs = nil
        dropUntilFlushed = false
        playingUtterance = nil
        reported = nil
        heldSince = nil
        if let notice { self.notice = notice }
        state = final
    }

    func appEnteredBackground() {
        cancelTalkHold()
        if voiceSessionID != nil { deps.diagnostics?.flush(ended: false) }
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

    func handle(_ heard: VoiceRecognizerEvent) {
        guard let event = conversation == nil ? heard : conversation?.own(heard) else { return }
        guard state.isActive, heldSince == nil else { return }
        if conversation?.closingSinceMs != nil || conversation?.ignoresMicrophone == true, !event.isFailure { return }
        if micMuted, !event.isFailure { return }
        if !echoCancellation, playbackPosition != nil, !event.isFailure { return }
        if talkMode == .holdToTalk, !event.isFailure {
            if case .final = event { guard awaitingFinal else { return } }
            else { guard isHoldingToTalk else { return } }
        }
        if awaitingFinal {
            switch event {
            case .activity, .speechStarted, .partial, .endOfUtterance: return
            case .final, .failed: break
            }
        }
        switch event {
        case .speechStarted:
            heardVoice()
        case .activity(let voiced, let ms):
            if voiced {
                heardVoice()
                activityLevel = 0.55 + Double((now / 256) % 5) * 0.08
            }
            if talkMode == .handsFree {
                let position = deps.audio.position
                gate.frame(voiced: voiced, durationMs: ms, playing: position != nil, nowMs: now)
                if voiced, let position { confirmTalkOver(partial, position: position) }
            }
            if voiced, playbackPosition == nil, !awaitingFinal { state = .hearing(partial: partial) }
            if !voiced { updateSilenceHold() }
            checkEndpoint()
            conversation?.frameAtMs = now
            checkConversation()
        case .partial(let text):
            guard tracker.isHearing || isHoldingToTalk else { return }
            partial = text
            if let position = deps.audio.position { confirmTalkOver(text, position: position) }
            if case .speaking = state, playbackPosition != nil { return }
            state = .hearing(partial: text)
            if silenceHold != nil { updateSilenceHold(); checkEndpoint() }
            // Words that change in a pause get the draft check again (one draft open at a time).
            considerDraft()
        case .endOfUtterance:
            // The model's hint, for hands-free only: Hold to talk has no timer to shorten. The tracker decides
            // what it is worth (complete words, the pace's floor of silence) and a voiced frame takes it back.
            guard deps.endOfUtteranceAssist, talkMode == .handsFree, tracker.isHearing else { return }
            deps.diagnostics?.count(.endOfUtteranceSignals)
            tracker.endOfUtterance(at: heardNow)
            updateSilenceHold()
            checkEndpoint()
        case .final(let text):
            // What the endpoint noted belongs to the final it asked for, not to one that comes unasked.
            let ending = awaitingFinal ? self.ending : nil
            self.ending = nil
            awaitingFinal = false
            let result = VoiceEndpointing.words(text).isEmpty ? submittedPartial : text
            submittedPartial = ""
            finished(result, ending: ending)
        case .failed(let message):
            let id = voiceSessionID
            deps.diagnostics?.problem(.recognizer)
            fail(message)
            if let id { forget(id) }
        }
    }

    func checkEndpoint() {
        guard talkMode == .handsFree, tracker.isHearing, !awaitingFinal,
              tracker.hasEnded(at: heardNow, transcript: partial) else { return }
        requestFinal(endedEarly: tracker.endedEarly(at: heardNow, transcript: partial))
    }

    /// A voiced frame: it starts an utterance or carries one on, restarts the hold and takes back an
    /// end-of-utterance signal that was waiting.
    func heardVoice() {
        let time = heardNow
        if let lastVoice = tracker.lastVoiceMs {
            if tracker.endOfUtteranceMs != nil, time - lastVoice < tracker.pace.endOfUtteranceFloorMs {
                deps.diagnostics?.count(.endOfUtteranceCancelled)
            }
        } else {
            if !isHoldingToTalk { utteranceStartMs = time; partial = "" }
            // New words right after the end-of-utterance rule ended a turn, with no reply playing: he was
            // probably not done. Counted so the floor can be judged from the Mac.
            if let ended = endedEarlyAtMs, time - ended <= Self.resumedWindowMs, playbackPosition == nil {
                deps.diagnostics?.count(.endOfUtteranceResumed)
            }
            endedEarlyAtMs = nil
        }
        tracker.voice(at: time)
        silenceHold = nil
        draftHeardVoice()
    }

    /// Finalize the words already said without waiting through silence. An empty final sends nothing.
    func sendNow() {
        guard talkMode == .handsFree, case .hearing = state, !micMuted, tracker.isHearing, !awaitingFinal else { return }
        requestFinal(fallback: partial)
    }

    /// `endedEarly`: the recognizer's end-of-utterance ended this utterance before the silence hold would have.
    func requestFinal(fallback: String = "", endedEarly: Bool = false) {
        ending = VoiceUtteranceEnd(
            lastVoiceMs: tracker.lastVoiceMs,
            holdMs: talkMode == .handsFree
                ? VoiceEndpointing.holdMs(for: partial, pace: tracker.pace, fixedMs: tracker.fixedHoldMs) : nil,
            endedEarly: endedEarly)
        submittedPartial = fallback
        awaitingFinal = true
        resetEndpoint()
        // What a conversation recorded after these words, while it got ready, is not part of them.
        if let conversation, conversation.lagMs > 0 { deps.recognizer.finishHeard() } else { deps.recognizer.finishUtterance() }
    }

    func updateSilenceHold() {
        guard talkMode == .handsFree, case .hearing = state, !awaitingFinal, let hold = tracker.silenceHold(transcript: partial),
              heardNow < hold.deadlineMs else { return }
        if silenceHold != hold { silenceHold = hold }
    }

    func resetEndpoint() {
        tracker.reset()
        silenceHold = nil
        draftTimer?.cancel()
        draftTimer = nil
    }

    /// A finished utterance: the vocabulary pass, the echo guard, then what the words become. `ending` is what the
    /// endpoint noted when it asked for this final: the timing for the bridge and whether the end was early.
    func finished(_ raw: String, ending: VoiceUtteranceEnd? = nil) {
        let text = deps.textPass(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        let spoken = memory.text(forUtteranceStartingAt: utteranceStartMs)
        defer { partial = "" }
        if VoiceEchoGuard.isEcho(text, spoken: spoken) {
            cancelDraft()
            gate.cancelCandidate()
            return settleState()
        }
        let intent = VoiceIntent.classify(text, turnRunning: chat.runningTurnID != nil)
        if let position = deps.audio.position { confirmTalkOver(text, position: position) }
        gate.cancelCandidate()
        switch intent {
        case .steer, .newTurn:
            if ending?.endedEarly == true {
                deps.diagnostics?.count(.endOfUtteranceSends)
                endedEarlyAtMs = now
            }
        default:
            break
        }
        // A draft becomes a turn only through the send of a new turn; anything else takes it back.
        if case .newTurn = intent {} else { cancelDraft() }
        switch intent {
        case .ignore:
            settleState()
        case .stopSpeaking:
            // Said to a phone that is silent anyway, "stop" or "never mind" is about the conversation itself.
            if conversation != nil, playbackPosition == nil, !deps.audio.hasQueuedAudio, chat.runningTurnID == nil {
                return end(why: .goodbye)
            }
            stopReplyAndListen()
        case .endVoice:
            stopSpeaking()
            end(why: .goodbye)
        case .stopTask:
            stopSpeaking()
            state = .listening
            run { [chat] in await chat.stopTurn() }
        case .steer(let words):
            state = .sending(text: words)
            if let turn = chat.runningTurnID, turn != attachedTurn { attach(turn) }
            conversation?.sent(+1)
            run { [weak self, chat, voiceSessionID] in
                let sent = await chat.steerSpoken(words, voiceSession: voiceSessionID)
                if !sent { self?.conversation?.sent(-1) }
                guard let self, case .sending = self.state else { return }
                if !sent {
                    self.deps.diagnostics?.problem(.steer)
                    self.notice = "That didn’t reach the running reply. It’s still in the chat to retry."
                    if self.conversation != nil { return self.end(notice: self.notice, why: .error) }
                }
                self.settleState()
            }
        case .newTurn(let words):
            guard let id = voiceSessionID else { return }
            state = .sending(text: words)
            // The send starts here: how long after his last voiced frame, and the hold he would have waited. It names
            // the open draft; the bridge uses it only when these are the draft's words.
            var timing = ending.map { VoiceSendTiming(speechEndToSendMs: $0.lastVoiceMs.map { now - $0 }, holdMs: $0.holdMs) }
            if let draft = confirmDraft() {
                timing = timing ?? VoiceSendTiming()
                timing?.draft = draft
            }
            conversation?.sent(+1)
            run { [weak self, chat, talk = conversation, clock = deps.clock] in
                let send = { @MainActor in await chat.sendVoiceTurn(words, voiceSession: id, timing: timing) }
                let sent: Bool
                if let talk {
                    guard let taken = await talk.handOver(clock, send, late: { self?.notTaken(talk) }) else { return }
                    sent = taken
                    talk.turn = chat.runningTurnID
                } else {
                    sent = await send()
                }
                if !sent { self?.conversation?.sent(-1) }
                guard let self, case .sending = self.state else { return }
                if !sent {
                    self.deps.diagnostics?.problem(.send)
                    self.notice = "That didn’t send. Your words are in the chat."
                    if self.conversation != nil { return self.end(notice: self.notice, why: .error) }
                }
                self.settleState()
            }
        }
    }

    /// Back to the state that fits what is happening now.
    func settleState() {
        guard state.isActive, heldSince == nil, !isHoldingToTalk else { return }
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
        conversation?.replyDue = true
        run { [weak self, transport = deps.transport] in
            do { try await transport.attachVoice(session: id, turnID: turn) }
            catch { if self?.voiceSessionID == id { self?.deps.diagnostics?.problem(.attach) } }
        }
    }

    // MARK: the microphone switch and its level

    /// The microphone's samples go to the recognizer and the level meter.
    func connectMicrophone() {
        guard captureLatch == nil, echoCancellation || playbackPosition == nil,
              conversation?.closingSinceMs == nil, conversation?.ignoresMicrophone != true else { return }
        let latch = VoiceCaptureLatch()
        captureLatch = latch
        let recognizer = deps.recognizer, meter = levelMeter
        let take: @Sendable ([Float]) -> Void = { samples in
            latch.admit {
                recognizer.feed(samples)
                meter.feed(samples)
            }
        }
        if let conversation { conversation.audio.sink = take } else { deps.audio.onSamples = take }
    }

    func disconnectMicrophone() {
        captureLatch?.close()
        captureLatch = nil
        deps.audio.onSamples = nil
        conversation?.audio.sink = nil
    }

    /// While a reply plays, and for a conversation from Standby while a long turn runs. What he was saying is dropped.
    func suspendMicrophone() {
        guard captureLatch != nil else { return }
        disconnectMicrophone()
        resetEndpoint()
        cancelDraft()
        awaitingFinal = false
        submittedPartial = ""
        partial = ""
        inputLevel = 0
        activityLevel = 0
        forgetBeforeReply()
        if case .hearing = state { settleState() }
    }

    /// Turns the microphone off or back on without ending voice mode. Off drops what he was saying and any barge
    /// still waiting for confirmation; replies keep playing.
    func setMicMuted(_ muted: Bool) {
        guard talkMode == .handsFree, state.isActive, muted != micMuted else { return }
        micMuted = muted
        guard muted else {
            if heldSince == nil { connectMicrophone() }
            return
        }
        disconnectMicrophone()
        resetEndpoint()
        cancelDraft()
        awaitingFinal = false
        submittedPartial = ""
        partial = ""
        deps.recognizer.reset()
        conversation?.recognizerForgot()
        gate.rearm()
        inputLevel = 0
        activityLevel = 0
        if case .hearing = state { settleState() }
    }

    /// The meter's next reading: the samples' loudness, or voice activity when no samples come (the demo).
    func updateLevel() {
        let measured = levelMeter.take()
        var next = measured ?? (levelMeter.hasSamples ? 0 : activityLevel)
        activityLevel *= 0.5
        switch state {
        case .listening, .hearing: if captureLatch == nil { next = 0 }
        default: next = 0
        }
        if abs(next - inputLevel) >= 0.02 || (next == 0 && inputLevel != 0) { inputLevel = next }
    }
}

extension VoiceSession {
    // MARK: Hold to talk

    var canStartTalkHold: Bool {
        guard talkMode == .holdToTalk, voiceSessionID != nil, !isHoldingToTalk, !awaitingFinal else { return false }
        switch state {
        case .listening, .waiting, .speaking: return true
        default: return false
        }
    }

    func beginTalkHold() {
        guard canStartTalkHold else { return }
        // Drop the reply first. The capture callback isn't connected until this is done.
        if state.isSpeaking || deps.audio.hasQueuedAudio { stopReplyAndListen() }
        deps.recognizer.reset()
        resetEndpoint()
        utteranceStartMs = now
        partial = ""
        isHoldingToTalk = true
        connectMicrophone()
        state = .hearing(partial: "")
    }

    func releaseTalkHold() {
        guard isHoldingToTalk else { return }
        disconnectMicrophone()
        isHoldingToTalk = false
        inputLevel = 0
        activityLevel = 0
        // Even a short press can contain a word the recognizer hasn't surfaced as a partial yet.
        // Wait only for the final text, never for the silence timer. Empty text sends nothing.
        requestFinal(fallback: partial)
    }

    func cancelTalkHold() {
        guard isHoldingToTalk else { return }
        disconnectMicrophone()
        isHoldingToTalk = false
        inputLevel = 0
        activityLevel = 0
        partial = ""
        resetEndpoint()
        deps.recognizer.reset()
        settleState()
    }

    func toggleTalkHold() {
        if isHoldingToTalk { releaseTalkHold() }
        else { beginTalkHold() }
    }
}

extension VoiceSession {
    // MARK: drafts (docs/voice/CONTRACT.md, v1.4 "Drafts")

    /// Silence after his last voiced frame before the words so far go to the Mac as a draft.
    static let draftAfterMs = 350

    /// Drafts go only in hands-free mode, on a bridge that lists them. Hold to talk and Send now make none.
    var sendsDrafts: Bool { deps.drafts && talkMode == .handsFree }

    /// He spoke: the open draft no longer holds his words, so it is cancelled, and the next pause is checked afresh.
    func draftHeardVoice() {
        cancelDraft()
        draftTimer?.cancel()
        draftTimer = nil
        guard sendsDrafts else { return }
        draftTimer = deps.clock.schedule(afterMs: Self.draftAfterMs) { [weak self] in
            self?.draftTimer = nil
            self?.considerDraft()
        }
    }

    /// At a pause of `draftAfterMs` or more: one draft of the words so far, when they read complete, no turn is
    /// running or starting in the chat and no draft holds these words already. Fire and forget: a failure, a 409 or
    /// a 404 only means there is no draft, and nothing else ever waits for the POST.
    func considerDraft() {
        guard sendsDrafts, state.isActive, heldSince == nil, !micMuted, !awaitingFinal, let voiceSession = voiceSessionID,
              let last = tracker.lastVoiceMs, now - last >= Self.draftAfterMs, VoiceEndpointing.shape(partial) == .complete,
              chat.runningTurnID == nil, let target = chat.draftChat else { return }
        // The words as the send will carry them: the same vocabulary pass, so a corrected name still matches.
        let text = deps.textPass(partial).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, openDraft?.matches(text) != true else { return }
        // The phone hearing its own reply never becomes a turn, so it gets no draft either.
        guard !VoiceEchoGuard.isEcho(text, spoken: memory.text(forUtteranceStartingAt: utteranceStartMs)) else { return }
        cancelDraft()  // words that changed in the pause replace the open draft: one at a time
        let draft = VoiceDraft(profile: target.profile, session: target.session, text: text)
        openDraft = draft
        deps.diagnostics?.count(.draftsSent)
        draftPost = trackDraftCall { [weak self, transport = deps.transport] in
            do {
                try await transport.openVoiceDraft(session: voiceSession, draft: draft)
            } catch {
                // Cancelled here, or refused (409, 404, no connection): no draft, and the send won't name it.
                guard let self, !Task.isCancelled, self.openDraft?.id == draft.id else { return }
                self.draftRefused = true
            }
        }
    }

    /// Takes the open draft back. Its POST is abandoned and the DELETE goes once the POST has ended, so the DELETE
    /// never reaches the bridge first. A refused draft is no draft: there is nothing to delete.
    func cancelDraft() {
        guard let draft = openDraft else { return }
        let refused = draftRefused, post = draftPost
        openDraft = nil
        draftRefused = false
        draftPost = nil
        post?.cancel()
        guard !refused, let voiceSession = voiceSessionID else { return }
        deps.diagnostics?.count(.draftsCancelled)
        trackDraftCall { [transport = deps.transport] in
            await post?.value
            try? await transport.cancelVoiceDraft(session: voiceSession, draftID: draft.id)
        }
    }

    /// The send of a new turn: the open draft's id, unless its POST was refused (then it is no draft). The words are not
    /// compared here: the bridge folds both its own way (contract v1.4) and uses the draft only when they match;
    /// otherwise its latency row says `mismatch` and the send runs as if there were no draft. The send ends the draft
    /// on the bridge, so no DELETE goes. No draft is open afterwards, and the send never waits for the draft's POST.
    func confirmDraft() -> String? {
        guard let draft = openDraft else { return nil }
        guard !draftRefused else {
            cancelDraft()
            return nil
        }
        openDraft = nil
        draftPost = nil
        deps.diagnostics?.count(.draftsAttached)
        return draft.id
    }

    @discardableResult
    func trackDraftCall(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let key = UUID()
        let task = Task { @MainActor [weak self] in
            await work()
            self?.draftCalls[key] = nil
        }
        draftCalls[key] = task
        return task
    }

    /// Waits until every draft call started so far has ended. Only tests wait for these; the session never does.
    func settleDrafts() async {
        while let call = draftCalls.values.first { await call.value }
    }
}

extension VoiceRecognizerEvent {
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}
