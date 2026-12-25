import Foundation
#if canImport(ZoneCoreVoice)
import ZoneCoreVoice
#endif

/// The playback half of `VoiceSession`: the bridge's audio stream, captions, barge-in, interruptions and feedback.
extension VoiceSession {
    static let reconnectDelaysMs = [500, 1_000, 2_000, 4_000]

    // MARK: the audio stream

    func openStream() {
        guard let id = voiceSessionID else { return }
        streamTask?.cancel()
        parser.reset()
        let stream = deps.transport.voiceAudio(session: id)
        streamTask = Task { @MainActor [weak self] in
            do {
                for try await chunk in stream {
                    guard let self, !Task.isCancelled else { return }
                    self.deps.diagnostics?.count(.streamBytes, by: chunk.count)
                    let skippedBefore = self.parser.skippedFrames
                    let frames = try self.parser.feed(chunk)
                    let skipped = self.parser.skippedFrames - skippedBefore
                    if skipped > 0 {
                        self.deps.diagnostics?.frame(.unknownWire, by: skipped)
                        #if DEBUG
                        NSLog("HMVoice frames skipped unknown wire type count=%d", skipped)
                        #endif
                    }
                    for frame in frames {
                        guard !Task.isCancelled else { return }
                        self.handle(frame)
                    }
                    self.reconnects = 0
                }
                guard let self, !Task.isCancelled else { return }
                self.streamDropped(error: nil)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.streamDropped(error: error)
            }
        }
    }

    /// The stream closed without `end`: reconnect (a new reader replaces the old; audio lost in between stays lost),
    /// unless the bridge says the voice session is gone.
    func streamDropped(error: Error?) {
        guard state.isActive, voiceSessionID != nil else { return }
        if let diagnostics = deps.diagnostics {
            switch error {
            case nil: diagnostics.problem(.streamClosed)
            case APIError.http?: diagnostics.problem(.streamHTTP)
            case is VoiceFrameParser.ParseError: diagnostics.problem(.frameParse)
            default: diagnostics.problem(.streamIO)
            }
        }
        if case APIError.http(404, _)? = error {
            return shutDown(state: .idle, notice: "Voice mode ended: the Mac closed the voice session.")
        }
        // 45 s without even a keepalive: the Mac is gone, and more tries only make him wait longer. A conversation has no screen
        // that shows it, so it is over then, and he hears that.
        let silent = conversation != nil && (error as? URLError)?.code == .timedOut
        guard !silent, reconnects < Self.reconnectDelaysMs.count else {
            let notice = "Voice mode ended: lost the connection to the Mac. The chat is unaffected."
            if let conversation { return macIsGone(conversation, notice) }
            return end(notice: notice)
        }
        let delay = Self.reconnectDelaysMs[reconnects]
        reconnects += 1
        // Whatever was queued belongs to the old connection.
        if deps.audio.hasQueuedAudio { deps.audio.dropQueued(); playbackStopped() }
        resetAudioBoundary()
        deps.clock.schedule(afterMs: delay) { [weak self] in
            guard let self, self.state.isActive, self.voiceSessionID != nil else { return }
            self.openStream()
        }
    }

    func handle(_ frame: VoiceFrameParser.Frame) {
        switch frame {
        case .pcm(let data):
            deps.diagnostics?.pcm(bytes: data.count)
            #if DEBUG
            NSLog("HMVoice frame pcm bytes=%d", data.count)
            #endif
            // A line about a tool that takes long is not the reply. Any other sound is taken for it.
            if let conversation, conversation.pieceKind != "progress", !data.isEmpty { conversation.settle(audioTurnID ?? conversation.turn) }
            guard !dropUntilFlushed, !isHoldingToTalk else { return }
            deps.audio.enqueue(pcm: data)
            if audioTurnID == nil { finishStandaloneAudioAfterIdle() }
        case .event(let json):
            handle(VoiceStreamEvent.decode(json))
        }
    }

    func handle(_ event: VoiceStreamEvent) {
        let kind: VoiceDiagnostics.Frame
        switch event {
        case .sentenceStart: kind = .sentenceStart
        case .turnEnd: kind = .turnEnd
        case .flushed: kind = .flushed
        case .end: kind = .end
        case .keepalive: kind = .keepalive
        case .unknown: kind = .unknownEvent
        }
        deps.diagnostics?.frame(kind)
        #if DEBUG
        NSLog("HMVoice frame event=%@", kind.rawValue)
        #endif
        switch event {
        case .sentenceStart(let start):
            guard !dropUntilFlushed else { return }
            // A reply may arrive after the press, before any speaker audio has started.
            if isHoldingToTalk { return barge(whileHearing: false) }
            resetAudioBoundary()
            audioTurnID = start.turnID
            conversation?.pieceKind = start.kind
            let sentence = VoiceSpokenSentence(utteranceID: start.utteranceID, turnID: start.turnID,
                                               kind: start.kind, text: start.spoken)
            sentences[start.utteranceID] = sentence
            if start.kind == "reply" {
                if lastReply.first?.turnID != start.turnID { lastReply = [] }
                lastReply.append(sentence)
            }
            deps.audio.beginUtterance(start.utteranceID)
        case .turnEnd(let turn):
            endedTurns.insert(turn)
            conversation?.replyDue = false
            if audioTurnID == turn { deps.audio.finishUtterance(); resetAudioBoundary() }
            checkConversation()
        case .flushed:
            // Everything before it that is still unplayed is dropped; new audio is wanted again.
            if !dropUntilFlushed, deps.audio.hasQueuedAudio { deps.audio.dropQueued() }
            dropUntilFlushed = false
            resetAudioBoundary()
            playbackStopped()
            if reportsPlayback, case .speaking = state, !tracker.isHearing { settleState() }
        case .end:
            // The bridge closed the voice session itself: nothing to delete.
            deps.diagnostics?.problem(.speechEnded)
            shutDown(state: .idle, notice: "Voice mode ended: the speech service on the Mac stopped. The chat is unaffected.")
        case .keepalive, .unknown:
            break
        }
    }

    func resetAudioBoundary() {
        standaloneAudioTimer?.cancel()
        standaloneAudioTimer = nil
        audioTurnID = nil
    }

    /// `say` and a reconnected mid-sentence stream have no reliable end marker. Don't strand a final sub-250 ms
    /// clip on an older bridge; a quiet period is the fallback only for these unframed cases.
    private func finishStandaloneAudioAfterIdle() {
        standaloneAudioTimer?.cancel()
        standaloneAudioTimer = deps.clock.schedule(afterMs: 250) { [weak self] in
            guard let self, !self.dropUntilFlushed else { return }
            self.deps.audio.finishUtterance()
            self.standaloneAudioTimer = nil
        }
    }

    // MARK: the clock tick: captions, drain, cough timeout, endpoint

    func scheduleTick() {
        tickTimer?.cancel()
        tickTimer = deps.clock.schedule(afterMs: Self.tickMs) { [weak self] in
            guard let self, self.state.isActive else { return }
            self.tick()
            self.checkConversation()
            guard self.state.isActive else { return }
            self.scheduleTick()
        }
    }

    func tick() {
        if talkMode == .handsFree { gate.tick(nowMs: now) }
        checkEndpoint()
        updateLevel()
        guard heldSince == nil else { return }
        if !reportsPlayback { observePlayback(deps.audio.position) }
        switch state {
        case .hearing, .sending, .preparing, .paused, .idle, .failed:
            return
        case .listening, .waiting, .speaking:
            if !tracker.isHearing { settleState() }
        }
    }

    /// What changed in playback: the tick's reading of the player, or (for a reporting player) its report.
    func observePlayback(_ position: VoicePlaybackPosition?) {
        if let position, position.utteranceID != playingUtterance {
            playingUtterance = position.utteranceID
            // After a barge, the next reply can be barged again.
            if gate.tripped { gate.rearm() }
            if let sentence = sentences[position.utteranceID] { memory.started(sentence.text, at: now) }
            if !echoCancellation, talkMode == .handsFree { suspendMicrophone() }
        } else if position == nil, playingUtterance != nil {
            playbackStopped()
        }
    }

    /// A reporting player says a piece started or the queue ran dry. Each report is its own transition, so a slow
    /// main actor cannot skip a caption: the piece's caption stays until its audio has finished or `flushed`.
    func playbackChanged(_ position: VoicePlaybackPosition?) {
        reported = position
        guard state.isActive, heldSince == nil else { return }
        observePlayback(position)
        switch state {
        case .listening, .waiting, .speaking:
            if !tracker.isHearing { settleState() }
        default:
            break
        }
    }

    func playbackStopped() {
        let wasPlaying = playingUtterance != nil
        playingUtterance = nil
        reported = nil
        memory.stopped(at: now)
        gate.cancelCandidate()
        if let conversation, !replyIsDue(conversation), !deps.audio.hasQueuedAudio { listenAgain(conversation) }
        if wasPlaying, !echoCancellation, talkMode == .handsFree, !micMuted, heldSince == nil { connectMicrophone() }
    }

    // MARK: barge-in and stopping speech

    func confirmTalkOver(_ text: String, position: VoicePlaybackPosition) {
        guard talkMode == .handsFree, !dropUntilFlushed else { return }
        let recent = memory.text(forUtteranceStartingAt: utteranceStartMs)
        let spoken = recent.isEmpty ? (sentences[position.utteranceID]?.text ?? "") : recent
        if gate.confirm(transcript: text, spoken: spoken, nowMs: now) { barge() }
    }

    /// Confirmed speech over the reply: drop what is left of it, tell the bridge once, and listen.
    func barge(whileHearing: Bool = true) {
        let heard = deps.audio.position
        if let conversation { conversation.settle(chat.runningTurnID ?? conversation.turn) }
        deps.diagnostics?.count(.gateBarges)
        deps.audio.dropQueued()
        resetAudioBoundary()
        playbackStopped()
        dropUntilFlushed = true
        if whileHearing { state = .hearing(partial: partial) }
        guard let id = voiceSessionID else { return }
        run { [weak self, transport = deps.transport] in
            do { try await transport.bargeVoice(session: id, utteranceID: heard?.utteranceID, heardMs: heard?.playedMs) }
            catch { if self?.voiceSessionID == id { self?.deps.diagnostics?.problem(.barge) } }
        }
    }

    /// A stop phrase: silence the reply now. The bridge is told when something is playing, or when a turn is
    /// running whose reply it would go on speaking.
    func stopSpeaking() {
        gate.cancelCandidate()
        guard deps.audio.hasQueuedAudio || playingUtterance != nil || chat.runningTurnID != nil else { return }
        if !dropUntilFlushed { barge(whileHearing: false) }
    }

    /// The stop phrase and the bar's stop button share this path. Neither cancels the chat turn.
    func stopReplyAndListen() {
        guard state.isActive, heldSince == nil else { return }
        stopSpeaking()
        if let conversation { listenAgain(conversation) }
        state = tracker.isHearing ? .hearing(partial: partial) : .listening
    }

    // MARK: interruptions (Zone's InterruptionPolicy)

    func handle(_ event: VoiceAudioEvent) {
        guard state.isActive else { return }
        switch event {
        case .interruptionBegan:
            // Standby takes its microphone back by itself when a call or Siri is over; nobody would be waiting here.
            if conversation != nil { return end(why: .interrupted) }
            guard InterruptionPolicy.began(heldSince == nil ? .recording : .held) == .hold else { return }
            deps.diagnostics?.count(.interruptions)
            heldSince = Date()
            gate.cancelCandidate()
            disconnectMicrophone()
            isHoldingToTalk = false
            resetEndpoint()
            cancelDraft()
            awaitingFinal = false
            submittedPartial = ""
            partial = ""
            deps.recognizer.reset()
            state = .paused
        case .interruptionEnded(let shouldResume):
            guard heldSince != nil else { return }
            let decision = InterruptionPolicy.ended(.held, wasStandingBy: false, shouldResume: shouldResume,
                                                    appActive: deps.appIsActive())
            if decision == .resume { resume() }
        case .routeChanged:
            // The player keeps its queue and reports the resumed caption itself.
            break
        case .failed(let message):
            let id = voiceSessionID
            deps.diagnostics?.problem(.audioRestart)
            fail(message)
            if let id { forget(id) }
        }
    }

    /// The app came to the front: a session still held resumes (iOS does not always report the end), or ends with
    /// its words kept once held past the policy's limit.
    func appBecameActive() {
        guard let heldSince else { return }
        switch InterruptionPolicy.foreground(heldSince: heldSince, now: Date()) {
        case .resume: resume()
        case .finish: end(notice: "Voice mode ended after a long interruption.")
        case .nothing: break
        }
    }

    func resume() {
        do {
            try deps.audio.start(route: deps.route)
        } catch {
            deps.diagnostics?.problem(.audioRestart)
            return end(notice: "Voice mode ended: the microphone did not come back after the interruption.")
        }
        heldSince = nil
        deps.recognizer.start()
        if talkMode == .handsFree, !micMuted { connectMicrophone() }
        observePlayback(playbackPosition)
        state = .listening
        settleState()
    }

    // MARK: feedback

    /// "Sounded wrong" and the other signals, about one spoken sentence (the latest reply's first when nil).
    func feedback(_ signal: VoiceFeedbackSignal, utteranceID: String? = nil, note: String? = nil) {
        guard let id = voiceSessionID else { return }
        let utterance = utteranceID ?? lastReply.first?.utteranceID
        run { [transport = deps.transport] in
            try? await transport.voiceFeedback(session: id, signal: signal, utteranceID: utterance, note: note)
        }
    }

    /// "Say that again": sends `repeat`, then speaks the sentence (or the whole latest reply) again through `say`.
    func repeatLast(utteranceID: String? = nil) {
        guard let id = voiceSessionID else { return }
        let text = utteranceID.flatMap { sentences[$0]?.text } ?? lastReply.map(\.text).joined(separator: " ")
        guard !text.isEmpty else { return }
        let utterance = utteranceID ?? lastReply.first?.utteranceID
        run { [transport = deps.transport] in
            try? await transport.voiceFeedback(session: id, signal: .repeat, utteranceID: utterance, note: nil)
            try? await transport.sayVoice(session: id, text: text, kind: .notice)
        }
    }
}

extension VoiceSession {
    // MARK: a conversation Standby started (docs/voice/STANDBY.md, section 8)

    /// How it went, once it is over. Nil in a session Standby did not start.
    var conversationResult: StandbyConversationResult? {
        guard let conversation else { return nil }
        // Ended by anything but a rule, a person or an interruption: something broke.
        return StandbyConversationResult(why: conversation.why ?? .error, sent: conversation.turns > 0,
                                         turns: conversation.turns, seconds: conversation.seconds)
    }

    /// The voice session on the Mac. A conversation waits for it as long as the Mac's time lasts. No answer, or no way there,
    /// means that it was not ready, as if the first request had failed. An answer that is an error is one.
    func openVoiceSession() async throws -> VoiceSessionInfo {
        let create = { [deps] in try await deps.transport.createVoiceSession(voice: deps.voice, tone: deps.tone) }
        guard let conversation, let mac = conversation.mac else { return try await create() }
        do {
            return try await mac.spend(create)
        } catch where !(error is APIError) {
            conversation.why = conversation.why ?? .notReady
            throw error
        }
    }

    /// The Mac did not take his question in time. If he ended the conversation before, his question stays on its way, as one
    /// from a chat does.
    func notTaken(_ talk: VoiceConversation) {
        guard state.isActive, conversation === talk else { return }
        deps.diagnostics?.problem(.send)
        macIsGone(talk, "That didn’t send: your Mac didn’t answer. Your words are in the message box.")
    }

    /// It sleeps, or the phone is out of its reach. A question on its way is taken back, so that it does not go out later by
    /// itself, and nothing he said after it is kept. Nothing more is asked of the Mac: it lets go by itself of a voice session
    /// that nobody listens to.
    private func macIsGone(_ talk: VoiceConversation, _ notice: String) {
        talk.takeBack()
        talk.why = talk.why ?? .error
        shutDown(state: .idle, notice: notice)
        draftCalls.values.forEach { $0.cancel() }
    }

    /// A reply starts to play. In a conversation, what the recognizer was given and has not heard yet goes too: it was
    /// recorded before the reply, and what comes while it plays is not kept (`VoiceHandedAudio`). After it he is heard live.
    func forgetBeforeReply() {
        guard let conversation else { return deps.recognizer.reset() }
        deps.recognizer.forgetWaiting()
        conversation.startsFromLive()
    }

    /// On every tick and every voice-activity frame: is it over? The count starts when it begins to listen, and again
    /// when a reply has finished. His voice holds the end back, but only words he sends start the count again: a cough
    /// is not speech.
    func checkConversation() {
        guard let talk = conversation, state.isActive else { return }
        if let since = talk.closingSinceMs { return checkClosingLine(talk, since: since) }
        talk.turn = chat.runningTurnID ?? talk.turn
        if talk.turns == 0 { talk.settle(talk.turn) }  // from before, and perhaps all of it was said by then
        if replyIsSilent(talk) { return end(why: .noAudio) }
        if chat.needsPerson { return sayItNeedsHim(talk) }
        talk.turnStoppedMs = talk.replyDue && chat.runningTurnID == nil ? talk.turnStoppedMs ?? now : nil
        checkSteering(talk)
        switch state {
        case .waiting where talk.turns > 0:
            talk.quietSinceMs = nil
            guard !deps.audio.hasQueuedAudio else { talk.idleSinceMs = nil; return }
            let since = talk.idleSinceMs ?? now
            talk.idleSinceMs = since
            if now - since >= talk.limits.idleTurnMs { end(why: .silence) }
        case .listening, .hearing, .waiting:  // waiting: for a turn from before, about which he has said nothing
            talk.idleSinceMs = nil
            // The turn is over in the chat, but the Mac may still be making the sound of it.
            let late = talk.turnStoppedMs.map { now - $0 < talk.limits.lateReplyMs } ?? false
            guard !late, !deps.audio.hasQueuedAudio else { talk.quietSinceMs = nil; return }
            let since = talk.quietSinceMs ?? now
            talk.quietSinceMs = since
            if case .hearing = state { return }
            guard !tracker.isHearing, !awaitingFinal else { return }
            let answered = talk.turns > 0
            // What he said while the models loaded may still be ahead of the recognizer: he was not silent before it
            // has caught up.
            if talk.lagMs > 0, now - max(talk.frameAtMs, since) < talk.limits.stuckMs { return }
            let due = since + (answered ? talk.limits.silenceMs : talk.limits.noSpeechMs)
            // Speech that began in time can still be in the frame the recognizer has not reported on: wait for that one.
            guard now >= due, talk.frameAtMs >= due || now >= due + 2 * VoiceWakeTail.endMs else { return }
            end(why: answered ? .silence : .noSpeech)
        default:
            (talk.quietSinceMs, talk.idleSinceMs) = (nil, nil)
        }
    }

    /// The Mac has ended its speech about what he asked (`turn_end`), no sound of the reply came, and the chat has its words.
    /// Nothing more will be said for that turn, so waiting would be waiting in silence: it is over, and he hears the two
    /// falling notes (`VoiceCenter`). A reply that is only late has no `turn_end` yet. The words come by another connection
    /// and can be the later of the two; a turn that never gets any has nothing to say. What he is saying now goes first.
    private func replyIsSilent(_ talk: VoiceConversation) -> Bool {
        guard let turn = talk.turn, endedTurns.contains(turn), !talk.settled.contains(turn), !tracker.isHearing, !awaitingFinal else { return false }
        if case .sending = state { return false }
        return chat.replyHasText
    }

    /// While a turn runs his words are for it, for as long as he goes on: 8 s after the last ones the microphone is ignored
    /// until the reply has been said. So talk near a pocketed phone during a long job never becomes a message. As with the
    /// silence after a reply, his voice holds this back and only words he sends start the count again.
    private func checkSteering(_ talk: VoiceConversation) {
        guard talk.turns > 0, replyIsDue(talk) else {
            if !deps.audio.hasQueuedAudio, playbackPosition == nil { listenAgain(talk) }
            return
        }
        let since = talk.steerSinceMs ?? now, due = since + talk.limits.steerMs
        talk.steerSinceMs = since
        guard now >= due, !talk.ignoresMicrophone, !tracker.isHearing, !awaitingFinal else { return }
        if case .sending = state { return }
        // As below: what he said in time can still be ahead of the recognizer.
        if talk.lagMs > 0, now - max(talk.frameAtMs, since) < talk.limits.stuckMs { return }
        guard talk.frameAtMs >= due || now >= due + 2 * VoiceWakeTail.endMs else { return }
        talk.ignoresMicrophone = true
        suspendMicrophone()
    }

    /// The turn runs, or it is over in the chat and the Mac may still be making the sound of its reply.
    private func replyIsDue(_ talk: VoiceConversation) -> Bool {
        if let turn = chat.runningTurnID { return !endedTurns.contains(turn) }
        return talk.replyDue && now - (talk.turnStoppedMs ?? now) < talk.limits.lateReplyMs
    }

    /// The reply has been said, or he asked for the word.
    private func listenAgain(_ talk: VoiceConversation) {
        talk.steerSinceMs = nil
        guard talk.ignoresMicrophone else { return }
        talk.ignoresMicrophone = false
        if !micMuted, heldSince == nil { connectMicrophone() }
    }

    static let needsHimLine = "That needs your OK in the app."

    /// A turn waits for his approval or an answer. The Mac reads the question out loud; with no screen in front of him
    /// one fixed line is said instead, nothing he says is taken for the answer, and the conversation is over. The chat
    /// posts its own notification for it, which opens it (`ChatModel.notify`).
    private func sayItNeedsHim(_ talk: VoiceConversation) {
        guard let id = voiceSessionID else { return }
        talk.closingSinceMs = now
        disconnectMicrophone()
        resetEndpoint()
        cancelDraft()
        awaitingFinal = false
        partial = ""
        deps.recognizer.reset()
        let heard = deps.audio.position
        deps.audio.dropQueued()
        resetAudioBoundary()
        playbackStopped()
        dropUntilFlushed = true
        state = .waiting
        run { [transport = deps.transport] in
            // One after the other: the barge empties the Mac's queue, and the line must not be in it yet.
            try? await transport.bargeVoice(session: id, utteranceID: heard?.utteranceID, heardMs: heard?.playedMs)
            try? await transport.sayVoice(session: id, text: Self.needsHimLine, kind: .notice)
        }
    }

    /// Over once the line has been said (a gap in it is not its end), or when it does not come.
    private func checkClosingLine(_ talk: VoiceConversation, since: Int) {
        let limit = talk.limits.closingLineMs
        if deps.audio.hasQueuedAudio, now - since < 2 * limit { (talk.closingHeard, talk.quietSinceMs) = (true, now); return }
        if now - (talk.quietSinceMs ?? now) >= 400 && talk.closingHeard || now - since >= limit { end(why: .silence) }
    }
}
