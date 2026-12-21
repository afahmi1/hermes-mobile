import Foundation

/// VoiceMode, the screens' side of voice mode: the question before the first download, the bar's life, cancelling a
/// download, the notice a failure leaves, the microphone switch and its level, and the feedback controls. Driven with
/// the fakes in VoiceFakes.swift and a fake clock; every wait is on a condition, never on wall time.
@main
struct VoiceModeTests {
    @MainActor static func main() async {
        await startsAndEnds()
        await asksBeforeDownloading()
        await cancelDuringDownload()
        await failuresLeaveNotices()
        await microphoneSwitchAndLevel()
        await feedbackControls()
        await stopsInlineClips()
        barWords()
        settingsAndWords()
        print("VoiceMode: ok")
    }

    @MainActor static func mode(_ rig: Rig, installed: Bool, made: (() -> Void)? = nil) -> VoiceMode {
        VoiceMode(make: { _, _ in made?(); return rig.session }, modelsInstalled: { installed })
    }

    /// Lets the start task and the session's work run until `done` holds (bounded, no clock).
    @MainActor static func until(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<5_000 where !done() { await Task.yield() }
        precondition(done(), "timed out waiting for: \(what)")
    }

    /// Voice mode pauses clips playing in the chat and takes the audio session back before its own setup, leaves the
    /// session alone while it runs, and hands it back to clips when it ends (InlineAudio).
    @MainActor static func stopsInlineClips() async {
        let rig = Rig()
        let voice = mode(rig, installed: true)
        var done: [InlineAudioPolicy.Effect] = []
        let saved = InlineAudio.shared.perform
        InlineAudio.shared.perform = { done.append($0) }
        defer { InlineAudio.shared.perform = saved }
        var paused = false
        InlineAudio.shared.played("clip") { paused = true }
        precondition(done == [.takeSession], "\(done)")
        voice.begin(rig.chat)
        precondition(paused && done == [.takeSession, .releaseSession], "voice start pauses the clip first: \(done)")
        InlineAudio.shared.played("clip") {}
        InlineAudio.shared.stopped("clip")
        precondition(done.count == 2, "a clip during voice mode never touches the session: \(done)")
        voice.end()
        await rig.drain()
        precondition(!voice.isOn && !InlineAudio.shared.policy.voiceActive, "voice mode's end is reported")
        InlineAudio.shared.played("clip") {}
        InlineAudio.shared.stopped("clip")
        precondition(done == [.takeSession, .releaseSession, .takeSession, .releaseSession], "\(done)")
    }

    @MainActor static func startsAndEnds() async {
        let rig = Rig()
        let voice = mode(rig, installed: true)
        var seen: [VoiceState] = []
        voice.onTransition = { seen.append($0) }
        voice.begin(rig.chat)
        precondition(voice.isOn && !voice.askingToDownload && !voice.downloading, "models on the phone: no question")
        await until("listening") { rig.session.state == .listening }
        precondition(seen.first == .preparing(progress: 0) && seen.last == .listening, "\(seen)")
        voice.begin(rig.chat)
        precondition(rig.transport.calls("create").count == 1, "a second tap does not start a second session")
        voice.end()
        precondition(!voice.isOn && voice.notice == nil && rig.session.state == .idle, "End: the bar goes, no notice")
        await rig.drain()
        precondition(rig.transport.calls("delete").count == 1 && rig.audio.stops == 1, "the voice session is deleted")
    }

    @MainActor static func asksBeforeDownloading() async {
        let rig = Rig()
        var made = 0
        let voice = mode(rig, installed: false) { made += 1 }
        voice.begin(rig.chat)
        precondition(voice.askingToDownload && !voice.isOn && made == 0, "asks before anything downloads")
        voice.declineDownload()
        precondition(!voice.askingToDownload && !voice.isOn && made == 0 && !rig.recognizer.prepared, "Not now: nothing")
        voice.begin(rig.chat)
        precondition(voice.askingToDownload, "asks again next time")
        var progress: [Double] = []
        voice.onTransition = { if case .preparing(let p) = $0, progress.last != p { progress.append(p) } }
        voice.agreeToDownload()
        precondition(made == 1 && voice.isOn && voice.downloading && !voice.askingToDownload)
        await until("listening") { rig.session.state == .listening }
        precondition(progress == [0, 0.5, 1], "download progress reaches the bar: \(progress)")
        let line = VoiceBarText.line(VoiceBarModel(state: .preparing(progress: 0.5), downloading: true))
        precondition(line == "Downloading the speech model: 50% of 230 MB", line ?? "nil")
        voice.end()
    }

    @MainActor static func cancelDuringDownload() async {
        let rig = Rig()
        rig.recognizer.prepareDelayMs = 60_000                  // a download that would take a minute
        rig.recognizer.prepareError = URLError(.cancelled)      // and fails once it is cancelled
        let voice = mode(rig, installed: false)
        var preparing = 0
        voice.onTransition = { if case .preparing = $0 { preparing += 1 } }
        voice.begin(rig.chat)
        voice.agreeToDownload()
        // The second report comes from the recognizer itself: the download is under way.
        await until("downloading") { preparing >= 2 }
        voice.end()                                             // Cancel
        precondition(!voice.isOn && voice.notice == nil && rig.session.state == .idle, "Cancel: back to the composer")
        for _ in 0..<500 { await Task.yield() }                 // the cancelled download unwinds and throws
        precondition(rig.session.state == .idle && rig.session.failure == nil && voice.notice == nil,
                     "a cancelled download is not a failure: \(rig.session.state)")
        precondition(rig.transport.calls("create").isEmpty && rig.audio.starts == 0, "nothing started after Cancel")
    }

    @MainActor static func failuresLeaveNotices() async {
        let noMic = Rig()
        noMic.micAllowed = false
        let a = mode(noMic, installed: false)
        a.begin(noMic.chat)
        a.agreeToDownload()
        await until("ended") { !a.isOn }
        precondition(a.notice == .init(text: "Voice mode needs the microphone.", action: .openSettings), "\(String(describing: a.notice))")
        precondition(!noMic.recognizer.prepared, "the microphone is asked first: no download after a no")

        let down = Rig()
        down.transport.createError = APIError.http(503, "The speech service on the Mac is not running.")
        let b = mode(down, installed: true)
        b.begin(down.chat)
        await until("ended") { !b.isOn }
        precondition(b.notice == .init(text: "The speech service on the Mac is not running. Typing works as usual.", action: nil))
        precondition(down.chat.sends.isEmpty && down.chat.stops == 0 && down.audio.starts == 0, "the chat is untouched")

        let broken = Rig()
        broken.recognizer.prepareError = URLError(.notConnectedToInternet)
        let c = mode(broken, installed: false)
        c.begin(broken.chat)
        c.agreeToDownload()
        await until("ended") { !c.isOn }
        precondition(c.notice?.action == .tryAgain && c.notice?.text.hasPrefix("The speech models could not load") == true)
        c.notice = nil
        broken.recognizer.prepareError = nil
        c.begin(broken.chat)
        precondition(c.askingToDownload && c.notice == nil, "Try again asks again, and the old notice goes")
    }

    @MainActor static func microphoneSwitchAndLevel() async {
        let rig = Rig()
        let voice = mode(rig, installed: true)
        voice.begin(rig.chat)
        await until("listening") { rig.session.state == .listening }
        rig.audio.onSamples?([Float](repeating: 0.1, count: 1_600))  // -20 dBFS
        rig.clock.advance(by: VoiceSession.tickMs)
        precondition(abs(rig.session.inputLevel - 0.75) < 0.01, "the meter follows the microphone: \(rig.session.inputLevel)")
        rig.clock.advance(by: VoiceSession.tickMs)
        precondition(rig.session.inputLevel == 0, "and falls when it goes quiet")

        rig.speak("hello there")
        guard case .hearing = rig.session.state else { preconditionFailure("hearing: \(rig.session.state)") }
        voice.toggleMicrophone()
        precondition(rig.session.micMuted && rig.audio.onSamples == nil, "mic off: no samples go anywhere")
        precondition(rig.session.state == .listening && rig.recognizer.resets == 1, "what he was saying is dropped")
        await rig.say("what time is it in Tokyo")
        precondition(rig.chat.sends.isEmpty && rig.recognizer.finishes == 0, "nothing is heard with the mic off")
        precondition(VoiceBarText.status(rig.session.state, micMuted: true) == "Mic off")
        voice.toggleMicrophone()
        precondition(!rig.session.micMuted && rig.audio.onSamples != nil, "mic back on")
        await rig.say("what time is it in Tokyo")
        precondition(rig.chat.sends.count == 1, "and he is heard again")
        voice.toggleMicrophone()
        voice.end()
        precondition(!rig.session.micMuted && rig.session.inputLevel == 0, "ending clears the switch: the next session starts with the mic on")
    }

    @MainActor static func feedbackControls() async {
        let rig = Rig()
        let voice = mode(rig, installed: true)
        voice.begin(rig.chat)
        await until("listening") { rig.session.state == .listening }
        await rig.say("where did zade put the scroll handler")
        await rig.receive(VoiceDemoStream.segments.turnA)
        rig.play("u_ack1")
        precondition(!voice.canGiveFeedback, "an acknowledgement is not a reply")
        rig.play("u_r1", ms: 300)
        precondition(voice.canGiveFeedback && !voice.feedbackNoted, "a reply playing: the controls show")
        voice.soundedWrong()
        voice.soundedWrong()
        voice.sayAgain()
        await rig.drain()
        precondition(rig.transport.calls("feedback").map(\.args) == [["misheard", "u_r1"], ["repeat", "u_r1"]], "\(rig.transport.calls)")
        precondition(voice.feedbackNoted && rig.transport.calls("say").count == 1, "noted once, said again once")
        rig.chat.runningTurnID = nil
        rig.play(nil)
        precondition(rig.session.state == .listening && voice.canGiveFeedback, "still offered just after the reply")
        await rig.say("thanks that helps")
        precondition(!voice.canGiveFeedback && !voice.feedbackNoted, "gone once his next words go out")
        voice.end()
    }

    static func barWords() {
        precondition(VoiceBarText.status(.hearing(partial: ""), micMuted: false) == "Hearing you")
        precondition(VoiceBarText.status(.preparing(progress: 0.2), micMuted: true) == "Getting ready")
        precondition(VoiceBarText.line(VoiceBarModel(state: .hearing(partial: ""))) == "…")
        precondition(VoiceBarText.line(VoiceBarModel(state: .preparing(progress: 0.3))) == "Loading the speech model…")
        precondition(VoiceBarText.line(VoiceBarModel(state: .waiting, botName: "Mentat"))?.hasPrefix("Mentat is working.") == true)
        precondition(VoiceBarText.line(VoiceBarModel(state: .listening, note: "That didn’t send.")) == "That didn’t send.")
        precondition(VoiceBarText.line(VoiceBarModel(state: .paused))?.contains("a call") == true, "paused says why")
        let hold = VoiceBarModel(state: .hearing(partial: "Check the logs and"),
                                 silenceHold: VoiceSilenceHold(startMs: 0, deadlineMs: 2_200))
        precondition(VoiceBarText.status(hold) == "Sending soon" && VoiceBarText.line(hold) == "Check the logs and")
    }

    /// Settings > Voice: nothing is sent to the speech service until he picks, and the personal words round-trip
    /// through Zone's vocabulary file.
    @MainActor static func settingsAndWords() {
        precondition(VoiceSettings.chosenVoice == nil && VoiceSettings.chosenTone == nil && VoiceSettings.voice == .female)
        precondition(VoiceSettings.replyPace == .natural && VoiceSettings.talkMode == .handsFree)
        UserDefaults.standard.setVolatileDomain([
            VoiceSettings.voiceKey: "male", VoiceSettings.toneKey: "thinking",
            VoiceSettings.replyPaceKey: "patient", VoiceSettings.talkModeKey: "holdToTalk",
        ], forName: UserDefaults.argumentDomain)
        precondition(VoiceSettings.chosenVoice?.serviceName == "caramel-2-male" && VoiceSettings.chosenTone == .thinking)
        precondition(VoiceSettings.replyPace == .patient && VoiceSettings.talkMode == .holdToTalk)
        UserDefaults.standard.setVolatileDomain([:], forName: UserDefaults.argumentDomain)
        precondition(VoiceSettings.attribution.contains("NVIDIA Open Model License") && VoiceSettings.attribution.contains("Zone (MIT)"))

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("voice-words-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let words = VoiceWords(store: PersonalVocabulary(fileURL: file))
        precondition(words.words.isEmpty && !words.add("   "), "nothing to add")
        precondition(words.add(" Zayd ") && words.add("zayd") && words.add("Thermocline"))
        precondition(words.words == ["Zayd", "Thermocline"], "trimmed, no case duplicates: \(words.words)")
        words.remove("Zayd")
        precondition(words.words == ["Thermocline"] && words.problem == nil)
        precondition(VoiceWords(store: PersonalVocabulary(fileURL: file)).words == ["Thermocline"], "kept on disk")
        let pass = VoiceTextPass.make(vocabulary: PersonalVocabulary(fileURL: file))
        precondition(pass("check the thermocline repo") == "Check the Thermocline repo.", pass("check the thermocline repo"))
    }
}
