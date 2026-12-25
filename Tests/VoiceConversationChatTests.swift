import Foundation

// Part C of a conversation from Standby (docs/voice/STANDBY.md, section 8): which chat it happens in, with no screen, and
// what makes it impossible. The fakes are in VoiceFakes.swift; the last scenarios use the real chat model.

@main @MainActor
struct VoiceConversationChatTests {
    static func main() async throws {
        settingAndPlace()
        await aNewChatAndTheSameOneAgain()
        await aPinnedChat()
        await notReady()
        await howItEndsFromOutside()
        try await theRealChats()
        print("VoiceConversationChat: ok (6 scenarios)")
    }

    static func waitFor(_ what: String, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        precondition(condition(), what)
    }

    static func freshDefaults() -> UserDefaults { UserDefaults(suiteName: "standby-chat-" + UUID().uuidString)! }
    static let noon = Date(timeIntervalSince1970: 1_798_200_000)

    // MARK: hm.standby.chat

    static func settingAndPlace() {
        let chats = VoiceConversationChats(defaults: freshDefaults())
        func place(_ bots: [String], after minutes: Double = 0, account: String? = "mac", lastTurn: Date? = nil) -> VoicePlace? {
            chats.place(bots: bots, account: account, now: noon + minutes * 60) { _ in lastTurn }
        }
        precondition(chats.setting == "new" && chats.pinned == nil, "what he has before he chose")
        precondition(place(["career", "default"]) == VoicePlace(bot: "default", session: nil))
        precondition(place(["career", "palace"]) == VoicePlace(bot: "career", session: nil), "no bot is called default: the first")
        precondition(place([]) == nil)

        let made = VoicePlace(bot: "default", session: "20261224_a")
        chats.remember(VoicePlace(bot: "default", session: nil), account: "mac", at: noon)
        precondition(place(["default"])?.session == nil, "a chat that was never sent to is not one to go back to")
        chats.remember(made, account: "mac", at: noon)
        precondition(place(["default"], after: 1) == made && place(["default"], after: 15) == made)
        precondition(place(["default"], after: 15.1)?.session == nil, "a quarter of an hour later it is a new subject")
        precondition(place(["default"], after: 40, lastTurn: noon + 30 * 60) == made, "he typed there in the meantime")
        precondition(place(["default"], after: -5)?.session == nil, "a clock that was set back")
        precondition(place(["default"], after: 1, account: "other mac")?.session == nil)
        precondition(place(["career"], after: 1) == VoicePlace(bot: "career", session: nil), "that bot is gone")

        chats.setting = "career/20261220_x/y"
        precondition(chats.pinned == VoicePlace(bot: "career", session: "20261220_x/y"))
        precondition(place(["default", "career"], after: 1) == chats.pinned, "pinned: never the recent one")
        precondition(place(["default"]) == nil, "its bot is gone: nothing is guessed")
        chats.setting = "career/"
        precondition(place(["default", "career"]) == nil)
        chats.setting = "new"
        precondition(place(["default"], after: 1) == made)
    }

    // MARK: the center, with no screen

    static func aNewChatAndTheSameOneAgain() async {
        let rig = Fixture()
        rig.host.made = FakeChat()
        rig.host.made?.place = nil  // not on the Mac before its first message
        let first = rig.run()
        await waitFor("listening") { rig.center.session?.state == .listening }
        precondition(rig.host.asked == [VoicePlace(bot: "default", session: nil)])
        precondition(rig.center.origin == .standby && rig.center.mode(for: rig.host.made!)?.isOn == true, "its screen shows the bar")
        rig.center.chatDidDisappear(rig.host.made!)
        await rig.say("prometheus what time is it in tokyo")
        precondition(rig.host.made?.sends.map(\.text) == ["what time is it in tokyo"], "the phrase from his settings is left out")
        rig.host.made?.place = VoicePlace(bot: "default", session: "new_1")
        rig.host.made?.runningTurnID = nil
        rig.clocks[0].advance(by: 30_000)
        let done = await first.value
        precondition(done.why == .silence && done.sent && done.turns == 1 && rig.center.session == nil, "\(done)")

        rig.now += 14 * 60
        let second = rig.run()
        await waitFor("again") { rig.center.session?.state == .listening }
        precondition(rig.host.asked.last == VoicePlace(bot: "default", session: "new_1"), "the same chat")
        rig.clocks[1].advance(by: 8_000)
        let quiet = await second.value
        precondition(quiet.why == .noSpeech && !quiet.sent)

        rig.now += 2 * 60
        let third = rig.run()
        await waitFor("and again") { rig.center.session?.state == .listening }
        precondition(rig.host.asked.last == VoicePlace(bot: "default", session: nil), "a wake with nothing said is not a turn")
        rig.center.stop()
        _ = await third.value
    }

    static func aPinnedChat() async {
        let rig = Fixture()
        rig.chats.setting = "career/20261220_x"
        rig.host.made = FakeChat()
        rig.host.made?.place = VoicePlace(bot: "career", session: "20261220_x")
        let run = rig.run()
        await waitFor("listening") { rig.center.session?.state == .listening }
        precondition(rig.host.asked == [VoicePlace(bot: "career", session: "20261220_x")])
        await rig.say("check the logs for today")
        rig.host.made?.runningTurnID = nil
        rig.clocks[0].advance(by: 30_000)
        let result = await run.value
        precondition(result.sent)
        rig.chats.setting = "new"
        let place = await rig.center.conversationPlace()
        precondition(place == VoicePlace(bot: "default", session: nil), "a pinned chat is not the new one to go on with")
    }

    /// Nothing starts and nothing is said, whatever is missing.
    static func notReady() async {
        func check(_ what: String, _ change: (Fixture) -> Void) async {
            let rig = Fixture()
            change(rig)
            let result = await rig.run().value
            precondition(result == .notReady, "\(what): \(result)")
            precondition(rig.audio.isEmpty && rig.center.session == nil, "\(what): no session, no sound")
        }
        await check("signed out, or the Mac has no bots") { $0.host.bots = [] }
        await check("the pinned chat's bot is gone") { $0.chats.setting = "gone/1" }
        await check("no voice_v1") { $0.features = [] }
        await check("no answer from the Mac") { $0.features = nil }
        await check("AI consent is missing for this chat's provider") { $0.ready = false }
        await check("the models are not on the phone") { $0.installed = false }
        await check("the chat could not be made") { $0.host.made = nil }
        await check("no app yet") { $0.gone = true }
        // What is missing is known before a chat is made for nothing.
        for change in [{ (rig: Fixture) in rig.features = [] }, { $0.installed = false }] {
            let rig = Fixture()
            change(rig)
            _ = await rig.run().value
            precondition(rig.host.asked.isEmpty)
        }
        // The gateway changes, he starts voice himself, or he turns the wake phrase off, while the chat is being found.
        for change in [{ (rig: Fixture) in rig.center.gatewayWillChange() }, { $0.center.beginFromScreen(FakeChat()) }, { $0.center.standbyLetsGo() }] {
            let rig = Fixture()
            rig.host.during = { change(rig) }
            let result = await rig.run().value
            precondition(result == .notReady && rig.center.origin != .standby)
            rig.center.stop()
        }
    }

    static func howItEndsFromOutside() async {
        func check(_ why: StandbyConversationResult.Why, _ what: String, _ change: (Fixture, Task<StandbyConversationResult, Never>) -> Void) async {
            let rig = Fixture()
            let run = rig.run()
            await waitFor("listening") { rig.center.session?.state == .listening }
            change(rig, run)
            let result = await run.value
            precondition(result.why == why && !rig.audio[0].isRunning, "\(what): \(result)")
            rig.center.stop()
        }
        await check(.user, "End in the chat") { rig, _ in rig.center.mode(for: rig.host.made!)?.end() }
        await check(.user, "voice in another chat") { rig, _ in rig.center.beginFromScreen(FakeChat()) }
        await check(.interrupted, "the app lets go of the audio") { rig, _ in rig.center.stop() }
        await check(.interrupted, "the wake phrase is turned off") { rig, _ in rig.center.standbyLetsGo() }
        await check(.interrupted, "another gateway") { rig, _ in rig.center.gatewayWillChange() }
        await check(.interrupted, "whoever waited is gone") { _, run in run.cancel() }
        await check(.interrupted, "the audio handed in is over") { rig, _ in rig.input?.finish() }

        // A chat asks him about the download meanwhile: that question is not Standby's to take away.
        let asking = Fixture(), chat = FakeChat()
        asking.installed = false
        asking.center.beginFromScreen(chat)
        asking.center.standbyLetsGo()
        precondition(asking.center.mode(for: chat)?.askingToDownload == true)

        // Ended before its session ever ran: the caller still gets its answer.
        let rig = Fixture()
        rig.whenMade = { Task { @MainActor in rig.center.mode(for: rig.host.made!)?.end() } }
        let result = await rig.run().value
        precondition(result == StandbyConversationResult(why: .user, sent: false, turns: 0, seconds: 0), "\(result)")
        precondition(rig.audio[0].starts == 0 && rig.center.session == nil)
    }

    // MARK: the real chats, against the sample Mac

    static func theRealChats() async throws {
        let flags: [String: Any] = [DemoMode.sampleKey: true, "HMDemoVoice": true]
        UserDefaults.standard.setVolatileDomain(flags, forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain([:], forName: UserDefaults.argumentDomain) }
        API.activate(DemoMode.login)
        let app = AppModel()  // the chats hold it weakly
        let bots = await app.voiceBots()
        precondition(!bots.isEmpty && bots == app.bots.map(\.id))
        let new = VoicePlace(bot: bots[0], session: nil)
        let screen = app.chat(for: ChatRef(profile: bots[0], sessionId: nil))
        let first = await app.voiceChat(new) as! ChatModel
        precondition(first === screen && first.place == nil, "an empty new chat on his screen is the one")

        // He has half a message in it. It stays there and the conversation gets a chat of its own.
        screen.draft = "half a thought"
        let own = await app.voiceChat(new) as! ChatModel
        precondition(own !== screen && own.place?.bot == bots[0] && own.place?.session != nil && own.composerIsBlank)
        precondition(screen.draft == "half a thought" && screen.place == nil)

        // A pinned chat where he left words in the message box: what he says goes out, what he typed stays.
        let pinned = await app.voiceChat(own.place!) as! ChatModel
        precondition(pinned === own, "one chat model per chat, so its screen shows the voice bar")
        pinned.draft = "typed before"
        let voice = try await API.shared.createVoiceSession(voice: nil, tone: nil)
        func sends() -> [VoiceDemoBridge.Request] {
            VoiceDemoBridge.recorded.filter { $0.method == "POST" && ($0.path.hasSuffix("/send") || $0.path.hasSuffix("/send-once")) }
        }
        let before = sends().count
        let refused = await pinned.sendVoiceTurn("what time is it", voiceSession: voice.id, timing: nil)
        precondition(!refused && sends().count == before && pinned.draft == "typed before", "no consent, no screen to ask on: nothing goes")

        UserDefaults.standard.setVolatileDomain(flags.merging([AIConsent.sampleKey: pinned.aiRecipients.map(\.slug)]) { $1 },
                                                forName: UserDefaults.argumentDomain)
        let sent = await pinned.sendVoiceTurn("what time is it", voiceSession: voice.id, timing: nil)
        precondition(sent, pinned.error ?? "")
        precondition(pinned.draft == "typed before", "his words are still in the message box: \(pinned.draft)")
        let body = try JSONSerialization.jsonObject(with: sends().last!.body) as! [String: Any]
        precondition(sends().count == before + 1 && body["text"] as? String == "what time is it", "\(body)")
        precondition((body["voice"] as? [String: Any])?["session"] as? String == voice.id)
        precondition(app.lastTurn(pinned.place!).map { abs($0.timeIntervalSinceNow) < 30 } == true)
        await pinned.stop()

        precondition(!pinned.needsPerson)
        pinned.questions = [ClarifyRequest(id: "q", runId: "r", generation: nil, question: "Which one?", choices: [], multiSelect: false)]
        precondition(pinned.needsPerson)
        pinned.questions = []
        pinned.approval = ApprovalRequest(id: "a", runId: "r", generation: nil, command: "rm", description: "Delete the logs",
                                          choices: ["once", "deny"], requestId: "a")
        precondition(pinned.needsPerson)
        pinned.approval = nil
        try? await API.shared.deleteVoiceSession(session: voice.id)
        withExtendedLifetime(app) {}
    }

    // MARK: fakes

    @MainActor final class FakeHost: VoiceConversationHost {
        var voiceAccount: String? = "mac"
        var bots = ["default", "career"]
        var made: FakeChat? = FakeChat()
        var asked: [VoicePlace] = []
        var during: (() -> Void)?
        func voiceBots() async -> [String] { bots }
        func voiceChat(_ place: VoicePlace) async -> VoiceChat? {
            asked.append(place)
            during?()
            return made
        }
        func lastTurn(_ place: VoicePlace) -> Date? { nil }
    }

    @MainActor final class Fixture {
        let host = FakeHost()
        let chats = VoiceConversationChats(defaults: freshDefaults())
        var features: [String]? = ["voice_v1"]
        var installed = true, ready = true, gone = false
        var now = noon
        var audio: [FakeAudio] = [], clocks: [ManualClock] = [], recognizers: [ScriptedVoiceRecognizer] = []
        var input: AsyncStream<[Float]>.Continuation?
        var whenMade: (() -> Void)?

        lazy var center = VoiceCenter(makeMode: { [unowned self] _ in
            VoiceMode(make: { [unowned self] chat, drafts in
                let player = FakeAudio(), clock = ManualClock(), recognizer = ScriptedVoiceRecognizer()
                audio.append(player)
                clocks.append(clock)
                recognizers.append(recognizer)
                whenMade?()
                return VoiceSession(chat: chat, dependencies: VoiceSessionDependencies(
                    transport: FakeTransport(), audio: player, recognizer: recognizer, clock: clock, talkMode: .holdToTalk, drafts: drafts))
            }, modelsInstalled: { [unowned self] in installed })
        }, readCapabilities: { [unowned self] in
            guard let features else { throw URLError(.timedOut) }
            return BridgeCapabilities(features: features, deviceID: "test", manageDevices: false)
        }, standbyReady: { [unowned self] _ in ready },
           conversations: VoiceConversationSetup(host: { [unowned self] in gone ? nil : host }, chats: chats,
                                                 phrases: { ["Hey Prometheus"] }, now: { [unowned self] in now }))

        func run() -> Task<StandbyConversationResult, Never> {
            let (audio, input) = AsyncStream.makeStream(of: [Float].self)
            self.input = input
            return Task { await center.runStandbyConversation(StandbyConversationRequest(audio: audio, earcon: false)) }
        }

        /// He talks straight on after the phrase, and stops.
        func say(_ words: String) async {
            let clock = clocks.last!, recognizer = recognizers.last!, before = host.made?.sends.count ?? 0
            for _ in 0..<5 { clock.advance(by: 256); recognizer.emit(.activity(voiced: true, durationMs: 256)) }
            recognizer.emit(.partial(words))
            recognizer.willHear(words)
            for _ in 0..<6 { clock.advance(by: 256); recognizer.emit(.activity(voiced: false, durationMs: 256)) }
            await waitFor("it went out") { host.made?.sends.count == before + 1 }
            await center.session?.settle()
        }
    }
}
