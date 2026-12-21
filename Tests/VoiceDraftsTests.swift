import Foundation

// Drafts (docs/voice/CONTRACT.md, v1.4 "Drafts") through VoiceSession, with the fakes and `Rig` in VoiceFakes.swift.
// The manual clock pins every moment: the draft at 350 ms of silence, its cancel on the next voiced frame, and a send
// that goes at the same millisecond with or without drafts, whatever the draft's POST does.

@main
struct VoiceDraftsTests {
    @MainActor static func main() async {
        await withoutTheCapabilityNothingChanges()
        await draftAtThePause()
        await noDraftForTrailingWordsOrBefore350()
        await noDraftInHoldToTalkOrFromSendNow()
        await noDraftWhileTheChatIsBusy()
        await speakingAgainCancelsAndTheNextPauseDraftsAgain()
        await sendNamesTheOpenDraftWhateverTheWords()
        await muteEndAndInterruptionCancel()
        await stopPhrasesSteersAndEchoCancel()
        await oneDraftAtATime()
        await aHangingOrFailingDraftNeverDelaysTheSend()
        print("VoiceDrafts: ok")
    }

    static func isDraftID(_ id: String) -> Bool { VoiceDraft.isValidID(id) }

    /// The POSTs the fake bridge got: id, text, profile, chat.
    @MainActor static func posts(_ rig: Rig) -> [[String]] { rig.transport.calls("draft").map(\.args) }
    @MainActor static func cancels(_ rig: Rig) -> [String] { rig.transport.calls("cancel").map { $0.args[0] } }

    /// Waits on a condition another thread makes true (a POST reaching the fake). Bounded at 2 s of wall time.
    @MainActor static func until(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<2_000 where !done() { try? await Task.sleep(for: .milliseconds(1)) }
        precondition(done(), "timed out waiting for: \(what)")
    }

    @MainActor static func ended(_ rig: Rig) async {
        rig.transport.releaseDrafts()
        await rig.drainDrafts()
        rig.session.end()
        await rig.drainDrafts()
    }

    /// The voice row's drafts counters once the session ended: sent, cancelled, attached.
    @MainActor static func counts(_ rig: Rig) -> [Int?] {
        ["drafts_sent", "drafts_cancelled", "drafts_attached"].map { rig.report[$0] as? Int }
    }

    /// Build 99's requests exactly: no draft call, no `draft` on the send, the same timing.
    @MainActor static func withoutTheCapabilityNothingChanges() async {
        let rig = Rig()
        await rig.start()
        rig.speak("where did zade put the scroll handler")
        rig.quiet(1_100)
        await rig.drainDrafts()
        precondition(rig.chat.sends.map(\.text) == ["Where did Zayd put the scroll handler."], "\(rig.chat.sends)")
        precondition(rig.chat.timings == [VoiceSendTiming(speechEndToSendMs: 1_100, holdMs: 1_100)], "\(rig.chat.timings)")
        precondition(rig.chat.timings.allSatisfy { $0?.draft == nil }, "no draft field")
        await ended(rig)
        precondition(rig.draftCalls.isEmpty, "no draft calls at all: \(rig.transport.calls)")
        precondition(rig.transport.calls.map(\.name) == ["create", "audio", "delete"], "\(rig.transport.calls)")
        precondition(counts(rig) == [0, 0, 0], "the counters are in the row, at zero: \(counts(rig))")
    }

    /// Complete words, 350 ms of silence: one draft of the words as the send will carry them; the send names it.
    @MainActor static func draftAtThePause() async {
        let rig = Rig(drafts: true)
        await rig.start()
        rig.speak("where did zade put the scroll handler")
        rig.quiet(350)
        await rig.drainDrafts()
        precondition(posts(rig).count == 1, "one draft at 350 ms: \(rig.transport.calls)")
        let id = posts(rig)[0][0]
        precondition(isDraftID(id), id)
        precondition(Array(posts(rig)[0].dropFirst()) == ["Where did Zayd put the scroll handler.", "default", "chat_test"],
                     "the vocabulary pass, this chat: \(posts(rig)[0])")
        precondition(rig.session.openDraft?.id == id && rig.recognizer.finishes == 0, "the hold still runs")
        rig.quiet(749)
        precondition(rig.recognizer.finishes == 0 && posts(rig).count == 1, "one draft per pause, the 1100 ms hold unchanged")
        rig.quiet(1)
        await rig.drainDrafts()
        precondition(rig.recognizer.finishes == 1 && rig.chat.sends.map(\.text) == ["Where did Zayd put the scroll handler."])
        precondition(rig.chat.timings == [VoiceSendTiming(speechEndToSendMs: 1_100, holdMs: 1_100, draft: id)],
                     "the send names the draft beside its timing: \(rig.chat.timings)")
        precondition(rig.session.openDraft == nil && cancels(rig).isEmpty, "confirmed, not cancelled")
        await ended(rig)
        precondition(cancels(rig).isEmpty, "a confirmed draft is not cancelled when voice mode ends")

        // The recognizer's end-of-utterance ends the turn at the 950 ms floor; the draft from 350 ms rides along.
        let early = Rig(drafts: true)
        await early.start()
        early.speak("what time is it in tokyo")
        early.recognizer.emit(.endOfUtterance)
        early.quiet(950)
        await early.drainDrafts()
        guard let draft = posts(early).first?[0] else { preconditionFailure("a draft before the early end") }
        precondition(early.chat.timings == [VoiceSendTiming(speechEndToSendMs: 950, holdMs: 1_100, draft: draft)],
                     "\(early.chat.timings)")
        await ended(early)
    }

    @MainActor static func noDraftForTrailingWordsOrBefore350() async {
        let trailing = Rig(drafts: true)
        await trailing.start()
        trailing.speak("check the logs and")
        trailing.quiet(2_200)
        await trailing.drainDrafts()
        precondition(trailing.chat.sends.map(\.text) == ["Check the logs and."] && trailing.draftCalls.isEmpty,
                     "trailing words: the hold, no draft: \(trailing.transport.calls)")
        precondition(trailing.chat.timings == [VoiceSendTiming(speechEndToSendMs: 2_200, holdMs: 2_200)])
        await ended(trailing)

        let soon = Rig(drafts: true)
        await soon.start()
        soon.speak("check the logs")
        soon.quiet(349)
        await soon.drainDrafts()
        precondition(soon.draftCalls.isEmpty, "349 ms is under the pause")
        soon.quiet(1)
        await soon.drainDrafts()
        precondition(posts(soon).count == 1, "at 350 ms exactly")
        await ended(soon)

        // A bare stop phrase reads incomplete on purpose: no draft for "stop".
        let stop = Rig(drafts: true)
        await stop.start()
        stop.speak("stop", frames: 1)
        stop.quiet(2_200)
        await stop.drainDrafts()
        precondition(stop.draftCalls.isEmpty, "\(stop.transport.calls)")
        await ended(stop)
    }

    @MainActor static func noDraftInHoldToTalkOrFromSendNow() async {
        let hold = Rig(talkMode: .holdToTalk, drafts: true)
        await hold.start()
        hold.session.beginTalkHold()
        hold.speak("check the logs")
        hold.quiet(1_000)
        hold.session.releaseTalkHold()
        await hold.drainDrafts()
        precondition(hold.chat.sends.map(\.text) == ["Check the logs."] && hold.draftCalls.isEmpty, "\(hold.transport.calls)")
        precondition(hold.chat.timings.first??.draft == nil)
        await ended(hold)

        let tap = Rig(pace: .patient, drafts: true)
        await tap.start()
        tap.speak("check the logs")
        tap.quiet(200)
        tap.session.sendNow()
        await tap.drainDrafts()
        precondition(tap.chat.sends.map(\.text) == ["Check the logs."] && tap.draftCalls.isEmpty,
                     "Send now before the pause makes no draft: \(tap.transport.calls)")
        precondition(tap.chat.timings.first??.draft == nil)
        tap.quiet(2_000)
        await tap.drainDrafts()
        precondition(tap.draftCalls.isEmpty, "and none after it")
        await ended(tap)

        // Send now makes no draft, but a draft the pause already sent is open: the send names it (same words).
        let late = Rig(pace: .patient, drafts: true)
        await late.start()
        late.speak("check the logs")
        late.quiet(400)
        await late.drainDrafts()
        let id = posts(late)[0][0]
        late.session.sendNow()
        await late.drainDrafts()
        precondition(late.chat.sends.map(\.text) == ["Check the logs."], "\(late.chat.sends)")
        precondition(late.chat.timings == [VoiceSendTiming(speechEndToSendMs: 400, holdMs: 1_800, draft: id)], "\(late.chat.timings)")
        precondition(posts(late).count == 1 && cancels(late).isEmpty, "\(late.transport.calls)")
        await ended(late)
    }

    /// No draft while a turn runs (his words would steer it) or when the chat cannot take one (no id on the Mac yet).
    @MainActor static func noDraftWhileTheChatIsBusy() async {
        let running = Rig(drafts: true)
        await running.start()
        running.chat.runningTurnID = "turn_x"
        running.speak("check the logs")
        running.quiet(1_100)
        await running.drainDrafts()
        precondition(running.chat.steers == ["Check the logs."] && running.draftCalls.isEmpty, "\(running.transport.calls)")
        await ended(running)

        let unborn = Rig(drafts: true)
        await unborn.start()
        unborn.chat.draftChat = nil
        unborn.speak("check the logs")
        unborn.quiet(1_100)
        await unborn.drainDrafts()
        precondition(unborn.chat.sends.map(\.text) == ["Check the logs."] && unborn.draftCalls.isEmpty)
        precondition(unborn.chat.timings == [VoiceSendTiming(speechEndToSendMs: 1_100, holdMs: 1_100)])
        await ended(unborn)
    }

    /// A voiced frame at 500 ms takes the draft back (its DELETE after its POST); the next pause drafts the longer
    /// words under a new id, and that is the one the send names.
    @MainActor static func speakingAgainCancelsAndTheNextPauseDraftsAgain() async {
        let rig = Rig(drafts: true)
        await rig.start()
        rig.speak("check the logs")
        rig.quiet(350)
        await rig.drainDrafts()
        let first = posts(rig)[0][0]
        rig.clock.advance(by: 150)
        rig.recognizer.emit(.activity(voiced: true, durationMs: 256))
        precondition(rig.session.openDraft == nil, "taken back the moment he speaks again")
        await rig.drainDrafts()
        precondition(cancels(rig) == [first], "\(rig.transport.calls)")
        let calls = rig.transport.calls.map { $0.name + " " + ($0.args.first ?? "") }
        precondition(calls.firstIndex(of: "draft " + first)! < calls.firstIndex(of: "cancel " + first)!, "DELETE after POST: \(calls)")
        rig.recognizer.emit(.partial("check the logs for today"))
        rig.recognizer.willHear("check the logs for today")
        rig.quiet(349)
        await rig.drainDrafts()
        precondition(posts(rig).count == 1, "the new pause has its own 350 ms")
        rig.quiet(1)
        await rig.drainDrafts()
        precondition(posts(rig).count == 2, "\(rig.transport.calls)")
        let second = posts(rig)[1][0]
        precondition(second != first && isDraftID(second) && posts(rig)[1][1] == "Check the logs for today.", "\(posts(rig))")
        rig.quiet(750)
        await rig.drainDrafts()
        precondition(rig.chat.sends.map(\.text) == ["Check the logs for today."], "\(rig.chat.sends)")
        precondition(rig.chat.timings == [VoiceSendTiming(speechEndToSendMs: 1_100, holdMs: 1_100, draft: second)], "\(rig.chat.timings)")
        precondition(cancels(rig) == [first], "the confirmed draft is not cancelled")
        await ended(rig)
        precondition(counts(rig) == [2, 1, 1], "two sent, one cancelled, one attached: \(counts(rig))")
    }

    /// The final words can differ from the partial the draft was made from. The send names the open draft either way:
    /// the bridge compares the words (its fold is the contract's) and its row says `used` or `mismatch`. The send ends
    /// the draft on the bridge, so no DELETE goes for it.
    @MainActor static func sendNamesTheOpenDraftWhateverTheWords() async {
        let same = Rig(drafts: true)
        await same.start()
        same.speak("check the logs")
        same.quiet(350)
        same.recognizer.willHear("Check   the LOGS!")
        same.quiet(750)
        await same.drainDrafts()
        let id = posts(same)[0][0]
        precondition(same.chat.timings.first??.draft == id && cancels(same).isEmpty, "folded words match: \(same.chat.timings)")
        await ended(same)

        let changed = Rig(drafts: true)
        await changed.start()
        changed.speak("check the logs")
        changed.quiet(350)
        changed.recognizer.willHear("check the log files")
        changed.quiet(750)
        await changed.drainDrafts()
        let stale = posts(changed)[0][0]
        precondition(changed.chat.sends.map(\.text) == ["Check the log files."], "\(changed.chat.sends)")
        precondition(changed.chat.timings == [VoiceSendTiming(speechEndToSendMs: 1_100, holdMs: 1_100, draft: stale)],
                     "other words: the send still names the open draft: \(changed.chat.timings)")
        precondition(cancels(changed).isEmpty && changed.session.openDraft == nil, "no DELETE, and no draft left open")
        await ended(changed)
        precondition(cancels(changed).isEmpty, "nor at the end: the send ended it on the bridge")
        precondition(counts(changed) == [1, 0, 1], "one sent, none cancelled, one attached: \(counts(changed))")
    }

    @MainActor static func muteEndAndInterruptionCancel() async {
        func drafted() async -> (Rig, String) {
            let rig = Rig(drafts: true)
            await rig.start()
            rig.speak("check the logs")
            rig.quiet(350)
            await rig.drainDrafts()
            return (rig, posts(rig)[0][0])
        }
        let (muted, mutedID) = await drafted()
        muted.session.setMicMuted(true)
        await muted.drainDrafts()
        precondition(cancels(muted) == [mutedID] && muted.session.openDraft == nil, "mute: \(muted.transport.calls)")
        muted.quiet(2_000)
        await muted.drainDrafts()
        precondition(muted.chat.sends.isEmpty && posts(muted).count == 1, "nothing goes out while muted")
        await ended(muted)

        let (ending, endingID) = await drafted()
        ending.session.end()
        await ending.drainDrafts()
        precondition(cancels(ending) == [endingID] && ending.transport.calls("delete").count == 1, "end: \(ending.transport.calls)")
        precondition(ending.chat.sends.isEmpty)

        let (call, callID) = await drafted()
        call.audio.onEvent?(.interruptionBegan)
        await call.drainDrafts()
        precondition(cancels(call) == [callID] && call.session.state == .paused, "a call drops his words: \(call.transport.calls)")
        await ended(call)
    }

    static func event(_ json: String) -> Data { VoiceDemoStream.frame(type: 1, payload: Data(json.utf8)) }

    /// A draft goes only to a new turn: a final that reads as a stop phrase, a goodbye, a steer or nothing takes it
    /// back. The phone hearing its own reply gets no draft at all.
    @MainActor static func stopPhrasesSteersAndEchoCancel() async {
        for (final, running) in [("stop", false), ("goodbye", false), ("what time is it", true), ("", false)] {
            let rig = Rig(drafts: true)
            await rig.start()
            rig.speak("what time is it")
            rig.quiet(350)
            await rig.drainDrafts()
            precondition(posts(rig).count == 1, "\(final): drafted")
            if running { rig.chat.runningTurnID = "turn_x" }  // a turn started meanwhile: the words steer it
            rig.recognizer.willHear(final)
            rig.quiet(750)
            await rig.drainDrafts()
            precondition(rig.chat.sends.isEmpty, "\(final): no new turn: \(rig.chat.sends)")
            precondition(cancels(rig) == [posts(rig)[0][0]] && rig.session.openDraft == nil, "\(final): \(rig.transport.calls)")
            precondition(running ? rig.chat.steers.count == 1 : rig.chat.steers.isEmpty, "\(final): \(rig.chat.steers)")
            await ended(rig)
            precondition(cancels(rig).count == 1, "\(final): cancelled once")
        }

        // A reply still playing after its turn ended, heard by the phone itself: complete words, but an echo.
        let echo = Rig(drafts: true)
        await echo.start()
        await echo.receive(event(#"{"type":"sentence_start","index":0,"utterance_id":"u_e1","turn_id":"turn_e","kind":"reply","spoken":"What time is it in Tokyo right now?"}"#)
                           + VoiceDemoStream.frame(type: 2, payload: Data(count: 48_000)))
        echo.play("u_e1", ms: 100)
        echo.speak("what time is it in tokyo right now", frames: 2)
        echo.quiet(1_100)
        await echo.drainDrafts()
        precondition(echo.draftCalls.isEmpty && echo.chat.sends.isEmpty, "an echo is no turn and no draft: \(echo.transport.calls)")
        await ended(echo)
    }

    /// Words that change in the pause with no new voiced frame (the recognizer settling): the old draft is cancelled
    /// as the new one goes, so the bridge never holds two. The same words again change nothing.
    @MainActor static func oneDraftAtATime() async {
        let rig = Rig(drafts: true)
        await rig.start()
        rig.speak("check the logs")
        rig.quiet(350)
        await rig.drainDrafts()
        let first = posts(rig)[0][0]
        rig.clock.advance(by: 50)
        rig.recognizer.emit(.partial("check the logs today"))
        rig.recognizer.willHear("check the logs today")
        precondition(rig.session.openDraft?.text == "Check the logs today.", "the new words' draft is the open one")
        await rig.drainDrafts()
        precondition(posts(rig).count == 2 && cancels(rig) == [first], "\(rig.transport.calls)")
        let second = posts(rig)[1][0]
        rig.recognizer.emit(.partial("check the logs today"))
        rig.quiet(256)
        await rig.drainDrafts()
        precondition(posts(rig).count == 2 && cancels(rig) == [first], "same words, same draft: \(rig.transport.calls)")
        rig.quiet(444)
        await rig.drainDrafts()
        precondition(rig.chat.timings == [VoiceSendTiming(speechEndToSendMs: 1_100, holdMs: 1_100, draft: second)], "\(rig.chat.timings)")
        await ended(rig)
    }

    /// The draft's POST runs on its own task. Hanging, refused (409) or failed, the send goes at the same millisecond
    /// as without drafts. A hanging draft is still open, so the send names it; a refused one is no draft.
    @MainActor static func aHangingOrFailingDraftNeverDelaysTheSend() async {
        let hung = Rig(drafts: true)
        hung.transport.holdDrafts = true
        await hung.start()
        hung.speak("check the logs")
        hung.quiet(350)
        await hung.drain()
        await until("the POST is waiting") { hung.transport.draftsHeld == 1 }
        let id = posts(hung)[0][0]
        hung.quiet(749)
        await hung.drain()
        precondition(hung.recognizer.finishes == 0 && hung.chat.sends.isEmpty, "1099 ms: the hold, as without drafts")
        hung.quiet(1)
        await hung.drain()  // waits for the send, never for the draft
        precondition(hung.transport.draftsHeld == 1, "the POST still hangs")
        precondition(hung.recognizer.finishes == 1 && hung.chat.sends.map(\.text) == ["Check the logs."], "\(hung.chat.sends)")
        precondition(hung.chat.timings == [VoiceSendTiming(speechEndToSendMs: 1_100, holdMs: 1_100, draft: id)], "\(hung.chat.timings)")
        await ended(hung)

        // Hanging, then he speaks again: the POST is abandoned and the DELETE still goes, after it.
        let abandoned = Rig(drafts: true)
        abandoned.transport.holdDrafts = true
        await abandoned.start()
        abandoned.speak("check the logs")
        abandoned.quiet(350)
        await until("the POST is waiting") { abandoned.transport.draftsHeld == 1 }
        abandoned.recognizer.emit(.activity(voiced: true, durationMs: 256))
        await abandoned.drainDrafts()
        precondition(abandoned.transport.draftsHeld == 0 && cancels(abandoned) == [posts(abandoned)[0][0]], "\(abandoned.transport.calls)")
        await ended(abandoned)

        for failure in [APIError.http(409, "A turn is running in this chat."), APIError.http(404, "unknown voice session"),
                        URLError(.notConnectedToInternet)] as [Error] {
            let refused = Rig(drafts: true)
            refused.transport.draftError = failure
            await refused.start()
            refused.speak("check the logs")
            refused.quiet(350)
            await refused.drainDrafts()
            precondition(posts(refused).count == 1 && refused.session.draftRefused, "\(failure)")
            refused.recognizer.emit(.partial("check the logs"))
            refused.quiet(749)
            await refused.drainDrafts()
            precondition(refused.recognizer.finishes == 0 && posts(refused).count == 1, "\(failure): no retry in the same pause")
            refused.quiet(1)
            await refused.drainDrafts()
            precondition(refused.chat.timings == [VoiceSendTiming(speechEndToSendMs: 1_100, holdMs: 1_100)],
                         "\(failure): no draft on the send, sent on time: \(refused.chat.timings)")
            await ended(refused)
            precondition(cancels(refused).isEmpty, "\(failure): nothing to cancel")
            precondition(counts(refused) == [1, 0, 0], "\(failure): one sent, none cancelled or attached: \(counts(refused))")
        }
    }
}
