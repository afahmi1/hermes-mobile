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
        await heHearsAtOnceThatItHeardHim()
        await noFirstSoundForNothing()
        await theFirstSoundIsNotInTheWay()
        await theMacTakesItsTime()
        await theModelsAreNotTheMac()
        await theMacRefuses()
        await theWakeAfterIt()
        await heFindsOutByEar()
        await overtakenWhileItWaits()
        await theMacTakesHisQuestion()
        await theMacNeverTakesHisQuestion()
        await whatHeSaysMeanwhile()
        await aQuestionThatIsNotLost()
        await theWakeAfterALostQuestion()
        await theMacGoesSilentInAReply()
        await theMacCannotSayTheReply()
        try await theRealChats()
        print("VoiceConversationChat: ok (22 scenarios)")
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

    // MARK: a Mac that does not answer

    static let never = Int.max

    /// Lets time pass until `done`, or until `ms` have gone by. It goes on only when everybody waits for it, so what is
    /// measured on this clock does not depend on how busy this computer is.
    static func pass(_ rig: Fixture, _ ms: Int, until done: () -> Bool = { false }) async {
        let end = rig.clock.nowMs + ms
        while true {
            for _ in 0..<20 { await Task.yield() }
            await waitFor("everybody waits: \(String(describing: rig.center.session?.state))") { done() || rig.atRest }
            guard !done(), rig.clock.nowMs < end else { return }
            rig.clock.advance(by: 50)
        }
    }

    /// One wake, with the sound on, on a Mac that takes `takes` milliseconds for each thing. `result` is nil when it listens.
    static func wake(_ rig: Fixture, takes: [String: Int], models: Int = 0) async -> (result: StandbyConversationResult?, run: Task<StandbyConversationResult, Never>) {
        (rig.mac.takes, rig.modelsMs) = (takes, models)
        let run = rig.run(earcon: true)
        await pass(rig, 90_000) { rig.result != nil || rig.center.session?.state == .listening }
        return (rig.result, run)
    }

    static func gaveUp(after seconds: Double) -> StandbyConversationResult {
        StandbyConversationResult(why: .notReady, sent: false, turns: 0, seconds: seconds)
    }

    /// After it gave up: he heard it, once, and nothing of this conversation is left on the phone. The connection that brought
    /// no answer is left behind with it; one that was refused is not there to be left.
    static func checkItIsOver(_ rig: Fixture, _ what: String, silent: Bool = true) async {
        precondition(rig.waysLeft == (silent ? 1 : 0), "\(what): \(rig.waysLeft)")
        precondition(rig.cannot.count == 1 && rig.cannot[0].begun == [VoiceEarcon.utteranceID]
            && rig.cannot[0].queuedBytes == VoiceEarcon.cannotPCM.count, "\(what): he hears that it can't")
        precondition(!rig.cannot[0].capturesMicrophone && rig.cannot[0].starts == 1 && rig.cannot[0].stops == 1, "\(what): it only plays")
        precondition((rig.audio + rig.sounds).allSatisfy { !$0.isRunning } && rig.center.session == nil, what)
        await waitFor("\(what): nothing waits for the Mac any more") { rig.mac.waiting == 0 }
        await waitFor("\(what): the microphone's stream is let go") { rig.streamsOpen == 0 }
    }

    // MARK: "I heard you"

    /// At the wake, before the Mac is asked for anything and before the models are there, and never a second time.
    static func heHearsAtOnceThatItHeardHim() async {
        let rig = Fixture(oneClock: true)
        let (result, run) = await wake(rig, takes: ["features": 3_000, "chat": 1_000, "voice": 1_000], models: 20_000)
        precondition(rig.atFirstRequest == VoiceEarcon.pcm.count, "with the player before the first request: \(String(describing: rig.atFirstRequest))")
        precondition(result == nil && rig.clock.nowMs == 25_000 && rig.soundsAt == [0], "at the wake, and none when it begins to listen: \(rig.soundsAt)")
        precondition(rig.sounds[0].given == [VoiceEarcon.pcm] && rig.sounds[0].begun == [VoiceEarcon.utteranceID])
        precondition(!rig.sounds[0].capturesMicrophone && rig.sounds[0].starts == 1 && rig.sounds[0].stops == 1, "it only plays, and is gone when it is over")
        precondition(rig.audio.count == 1 && rig.audio[0].given.isEmpty && rig.audio[0].starts == 1, "the session's own player says replies only")
        await rig.say("prometheus what time is it in tokyo")
        precondition(rig.host.made?.sends.map(\.text) == ["what time is it in tokyo"])
        rig.center.stop()
        _ = await run.value
        precondition(rig.sounds.count == 1)

        let dead = Fixture(oneClock: true)
        let (over, _) = await wake(dead, takes: ["features": never])
        precondition(over == gaveUp(after: 8) && dead.soundsAt == [0, 8_000], "\(dead.soundsAt)")
        precondition(dead.sounds.map(\.given) == [[VoiceEarcon.pcm], [VoiceEarcon.cannotPCM]], "up at the wake, down at eight seconds")
    }

    /// It says that a conversation comes. There is none where this phone knows that by itself, and none without his setting.
    static func noFirstSoundForNothing() async {
        for (what, change) in [("no app yet", { (rig: Fixture) in rig.gone = true }), ("signed out", { $0.host.voiceAccount = nil }),
                               ("the models are not on the phone", { $0.installed = false })] {
            let rig = Fixture(oneClock: true)
            change(rig)
            _ = await wake(rig, takes: ["features": 1_000])
            precondition(rig.heard.isEmpty, what)
            rig.center.stop()
        }
        let off = Fixture(oneClock: true)
        let quiet = off.run(earcon: false)
        await pass(off, 9_000) { off.result != nil || off.center.session?.state == .listening }
        precondition(off.sounds.isEmpty && off.audio[0].given.isEmpty, "his setting: no sound")
        off.center.stop()
        _ = await quiet.value

        let gone = Fixture(oneClock: true)
        let run = gone.run(earcon: true)
        run.cancel()
        _ = await run.value
        precondition(gone.sounds.isEmpty, "Standby was turned off before it began")
    }

    /// It is played to its end, but nothing waits for it that need not, and nobody hears two sounds at once.
    static func theFirstSoundIsNotInTheWay() async {
        let rig = Fixture(oneClock: true)
        rig.soundsHold = true
        rig.mac.takes = ["features": 100, "chat": never]
        let run = rig.run(earcon: true)
        await pass(rig, 200)
        precondition(rig.host.asked.count == 1 && rig.sounds[0].isRunning, "the Mac is asked while it plays")
        rig.center.gatewayWillChange()
        let taken = await run.value
        precondition(taken.why == .notReady && !rig.sounds[0].isRunning && rig.sounds.count == 1, "cut short: \(taken)")

        let refused = Fixture(oneClock: true)
        refused.soundsHold = true
        refused.mac.refuses = "features"
        let ending = refused.run(earcon: true)
        await pass(refused, 150)
        precondition(refused.sounds.count == 1 && refused.sounds[0].isRunning, "no way to the Mac is known before the first sound is over")
        refused.sounds[0].finishPlaying()
        refused.clock.advance(by: 20)
        await pass(refused, 50)
        precondition(refused.cannot.count == 1 && !refused.sounds[0].isRunning && refused.sounds[1].isRunning, "and then he hears it")
        refused.sounds[1].finishPlaying()
        refused.clock.advance(by: 20)
        await pass(refused, 100) { refused.result != nil }
        let over = await ending.value
        precondition(over.why == .notReady && over.seconds <= 0.3, "\(over)")

        // Without that player there is no sound. The conversation goes on.
        let mute = Fixture(oneClock: true)
        mute.soundsFail = true
        let (listens, going) = await wake(mute, takes: [:])
        precondition(listens == nil && mute.sounds.count == 1 && mute.sounds[0].given.isEmpty && !mute.sounds[0].isRunning)
        mute.center.stop()
        _ = await going.value
    }

    /// Eight seconds for everything the Mac is asked before the session can listen, together and not each.
    static func theMacTakesItsTime() async {
        for takes in [["features": 7_000], ["features": 2_000, "bots": 2_000, "chat": 2_000, "voice": 1_000]] {
            let rig = Fixture(oneClock: true)
            let (result, run) = await wake(rig, takes: takes)
            precondition(result == nil && rig.clock.nowMs == 7_000, "seven seconds are fine: \(String(describing: result)) at \(rig.clock.nowMs), \(takes)")
            precondition(rig.cannot.isEmpty && rig.waysLeft == 0 && rig.heard.count == 1)
            await pass(rig, 9_000) { rig.result != nil }
            let quiet = await run.value
            precondition(quiet.why == .noSpeech && quiet.seconds == Double(rig.clock.nowMs) / 1_000 && quiet.seconds > 13,
                         "counted from the wake: \(quiet)")
        }
        for takes in [["features": 9_000], ["features": never], ["bots": 9_000], ["chat": never], ["voice": 9_000], ["voice": never],
                      ["features": 4_000, "chat": 5_000], ["features": 3_000, "bots": 3_000, "chat": 2_500, "voice": 500]] {
            let rig = Fixture(oneClock: true)
            let (result, _) = await wake(rig, takes: takes)
            precondition(result == gaveUp(after: 8), "eight are the end: \(String(describing: result)) at \(rig.clock.nowMs), \(takes)")
            await checkItIsOver(rig, "\(takes)")
        }
    }

    /// Loading the speech models can take a minute the first time. That is the phone's own time.
    static func theModelsAreNotTheMac() async {
        let rig = Fixture(oneClock: true)
        let (result, run) = await wake(rig, takes: ["features": 3_000, "voice": 4_000], models: 54_000)
        precondition(result == nil && rig.clock.nowMs == 61_000, "\(String(describing: result)) at \(rig.clock.nowMs)")
        rig.center.stop()
        _ = await run.value

        // Three seconds before the models and five after them are the Mac's eight.
        let late = Fixture(oneClock: true)
        let (over, _) = await wake(late, takes: ["features": 3_000, "voice": 6_000], models: 30_000)
        precondition(over == gaveUp(after: 38), "\(String(describing: over))")
        precondition(late.soundsAt == [0, 38_000] && late.heard.count == 1, "he had heard that it heard him")
        await checkItIsOver(late, "after the models")
    }

    /// No connection at all is known at once, whatever it was about to ask.
    static func theMacRefuses() async {
        for what in ["features", "bots", "chat", "voice"] {
            let rig = Fixture(oneClock: true)
            rig.mac.refuses = what
            let (result, _) = await wake(rig, takes: [:])
            precondition(result == gaveUp(after: 0), "\(what): \(String(describing: result))")
            await checkItIsOver(rig, "refused: " + what, silent: false)
        }
    }

    /// The Mac is back, and he says the phrase again as soon as he heard that it could not be reached.
    static func theWakeAfterIt() async {
        for silent in ["features", "bots", "chat", "voice"] {
            let rig = Fixture(oneClock: true)
            let (first, _) = await wake(rig, takes: [silent: never])
            precondition(first == gaveUp(after: 8))
            await checkItIsOver(rig, "first wake, " + silent)
            let from = rig.clock.nowMs
            let (second, run) = await wake(rig, takes: [:])
            precondition(second == nil && rig.clock.nowMs - from <= 100, "\(silent): \(String(describing: second)) after \(rig.clock.nowMs - from) ms")
            await rig.say("prometheus what time is it in tokyo")
            precondition(rig.host.made?.sends.map(\.text) == ["what time is it in tokyo"] && rig.cannot.count == 1)
            rig.center.stop()
            let result = await run.value
            precondition(result.sent && result.seconds < 5, "its own time only: \(result)")
        }
    }

    /// The sound is played to its end before Standby gets the microphone's audio back, and never without his setting.
    static func heFindsOutByEar() async {
        let rig = Fixture(oneClock: true)
        rig.soundsHold = true
        rig.mac.takes = ["features": never]
        let run = rig.run(earcon: true)
        await pass(rig, 250)
        rig.sounds[0].finishPlaying()
        await pass(rig, 8_000)
        precondition(rig.cannot.first?.isRunning == true && rig.cannot[0].hasQueuedAudio && rig.result == nil, "still playing")
        rig.cannot[0].finishPlaying()
        rig.clock.advance(by: 20)
        await pass(rig, 1_000) { rig.result != nil }
        let ended = await run.value
        precondition(ended.why == .notReady && (8.2...8.4).contains(ended.seconds) && !rig.cannot[0].isRunning, "\(ended)")

        // A player that never says it is done does not keep Standby from listening, and neither does one that cannot start.
        let stuck = Fixture(oneClock: true)
        stuck.soundsHold = true
        let (over, _) = await wake(stuck, takes: ["features": never])
        precondition(over?.why == .notReady && over!.seconds < 9.6 && !stuck.cannot[0].isRunning, "\(String(describing: over))")
        let mute = Fixture(oneClock: true)
        mute.soundsFail = true
        let (silent, _) = await wake(mute, takes: ["features": never])
        precondition(silent == gaveUp(after: 8) && mute.sounds.count == 2 && mute.sounds.allSatisfy { $0.given.isEmpty && !$0.isRunning })

        let off = Fixture(oneClock: true)
        off.mac.takes = ["features": never]
        let quiet = off.run(earcon: false)
        await pass(off, 9_000) { off.result != nil }
        let unheard = await quiet.value
        precondition(unheard == gaveUp(after: 8) && off.sounds.isEmpty, "his setting: no sound")

        // The Mac answered and said no. That is an error as before, and the chat says what it was.
        let down = Fixture(oneClock: true)
        down.mac.failsVoice = APIError.http(503, "The speech service on the Mac is not running.")
        let (error, _) = await wake(down, takes: [:])
        precondition(error?.why == .error && down.cannot.isEmpty)
    }

    /// He starts voice himself, changes the Mac or turns Standby off: the wait is over at once, and there is nothing to tell him.
    static func overtakenWhileItWaits() async {
        for silent in ["features", "bots", "chat"] {
            for (what, change) in [("another gateway", { (rig: Fixture, _: Task<StandbyConversationResult, Never>) in rig.center.gatewayWillChange() }),
                                   ("voice on the screen", { rig, _ in rig.center.beginFromScreen(FakeChat()) }),
                                   ("whoever waited is gone", { _, run in run.cancel() })] {
                let rig = Fixture(oneClock: true)
                rig.mac.takes = [silent: never]
                let run = rig.run(earcon: true)
                await pass(rig, 2_000)
                precondition(rig.mac.waiting == 1 && rig.result == nil)
                change(rig, run)
                await waitFor("\(silent), \(what)") { rig.result != nil }
                precondition(rig.result == gaveUp(after: 2) && rig.cannot.isEmpty && rig.waysLeft == 0 && rig.center.origin != .standby,
                             "\(silent), \(what): \(rig.result!)")
                precondition(rig.sounds.allSatisfy { !$0.isRunning })
                await waitFor("\(silent), \(what): nothing waits") { rig.mac.waiting == 0 && rig.streamsOpen == 0 }
                rig.center.stop()
            }
        }
    }

    // MARK: a question on its way

    /// A conversation that listens, on a Mac that needs `ms` to take a message, and his question, just handed over. `at`: when.
    static func asked(_ ms: Int, earcon: Bool = true, _ words: String = "what time is it in tokyo") async -> (rig: Fixture, run: Task<StandbyConversationResult, Never>, at: Int) {
        let rig = Fixture(oneClock: true)
        rig.mac.takes = ["send": ms]
        let run = rig.run(earcon: earcon)
        await pass(rig, 1_000) { rig.center.session?.state == .listening }
        await rig.ask(words)
        precondition(rig.host.made?.handedOver == [words] && rig.host.made?.sends.isEmpty == true && rig.mac.waiting == 1)
        return (rig, run, rig.clock.nowMs)
    }

    /// Seven seconds are slow, and fine. Once the Mac has it, a turn may take as long as it takes.
    static func theMacTakesHisQuestion() async {
        let (rig, run, at) = await asked(7_000)
        await pass(rig, 6_900)
        precondition(rig.result == nil && rig.center.session?.state == .sending(text: "what time is it in tokyo"))
        await pass(rig, 200)
        precondition(rig.host.made?.sends.count == 1 && rig.center.session?.state == .waiting, "taken: \(String(describing: rig.center.session?.state))")
        await pass(rig, 120_000)
        precondition(rig.result == nil && rig.center.session?.state == .waiting, "two minutes of work are not a hang")
        rig.host.made?.runningTurnID = nil
        let done = await end(of: run, rig, within: 60_000)
        precondition(done.why == .silence && done.turns == 1 && done.sent && rig.clock.nowMs > at + 127_000, "\(done)")
        precondition(rig.cannot.isEmpty && rig.waysLeft == 0)
    }

    /// After eight seconds he hears that it did not work, and that was all: the question does not go out later.
    static func theMacNeverTakesHisQuestion() async {
        for (ms, earcon) in [(9_000, true), (never, true), (never, false)] {
            let (rig, run, at) = await asked(ms, earcon: earcon)
            await pass(rig, 7_900)
            precondition(rig.result == nil && rig.cannot.isEmpty)
            let over = await end(of: run, rig, within: 80_000)
            precondition(over == StandbyConversationResult(why: .error, sent: false, turns: 0, seconds: Double(at + 8_000) / 1_000),
                         "\(ms): \(over), asked at \(at)")
            precondition(rig.soundsAt == (earcon ? [0, at + 8_000] : []) && rig.cannot.count == (earcon ? 1 : 0), "\(rig.soundsAt)")
            precondition(rig.waysLeft == 1, "the next wake gets a new connection")
            await pass(rig, 40_000)
            checkNothingIsLeft(rig, "\(ms)")
            precondition(rig.host.made!.sends.isEmpty && rig.host.made!.steers.isEmpty && rig.host.made!.handedOver.count == 1, "never later")
        }
    }

    /// How it ended. One that goes on after `ms` is a failure of the test and not a test that never ends.
    static func end(of run: Task<StandbyConversationResult, Never>, _ rig: Fixture, within ms: Int) async -> StandbyConversationResult {
        await pass(rig, ms) { rig.result != nil }
        precondition(rig.result != nil, "still going on at \(rig.clock.nowMs) ms: \(String(describing: rig.center.session?.state))")
        return await run.value
    }

    static func checkNothingIsLeft(_ rig: Fixture, _ what: String) {
        precondition(rig.mac.waiting == 0 && rig.streamsOpen == 0 && rig.center.session == nil, "\(what): \(rig.mac.waiting) requests")
        precondition((rig.audio + rig.sounds).allSatisfy { !$0.isRunning }, what)
    }

    /// His next words wait until the Mac has the question. Then they are for its turn, and without it they are for nobody.
    static func whatHeSaysMeanwhile() async {
        let (rig, run, at) = await asked(7_000)
        await rig.ask("and in celsius please")
        precondition(rig.clock.nowMs < at + 6_000 && rig.host.made!.handedOver.count == 1 && rig.host.made!.steers.isEmpty)
        await pass(rig, at + 7_100 - rig.clock.nowMs)
        precondition(rig.host.made!.sends.map(\.text) == ["what time is it in tokyo"])
        await waitFor("and what he added") { rig.host.made!.handedOver.count + rig.host.made!.steers.count == 2 }
        rig.center.stop()
        let both = await run.value
        precondition(both.turns == 2 && both.sent)

        let (lost, ending, from) = await asked(never)
        await lost.ask("are you coming to dinner")
        await pass(lost, 1_000)
        lost.recognizers.last!.emit(.activity(voiced: true, durationMs: 256))  // and in the middle of a word
        let over = await end(of: ending, lost, within: 20_000)
        // The test's clock goes on in steps of 50 ms.
        let took = Int((over.seconds * 1_000).rounded()) - from
        precondition(over.why == .error && over.turns == 0 && !over.sent && (8_000...8_050).contains(took), "\(over), asked at \(from)")
        await pass(lost, 40_000)
        precondition(lost.host.made!.handedOver == ["what time is it in tokyo"] && lost.host.made!.steers.isEmpty && lost.host.made!.sends.isEmpty)
        checkNothingIsLeft(lost, "what he said meanwhile")
    }

    /// A Mac that says no is an error at once, as before. And who ends the conversation himself did ask: that goes out.
    static func aQuestionThatIsNotLost() async {
        let rig = Fixture(oneClock: true)
        rig.mac.refuses = "send"
        let run = rig.run(earcon: true)
        await pass(rig, 1_000) { rig.center.session?.state == .listening }
        await rig.ask("what time is it in tokyo")
        let no = await end(of: run, rig, within: 1_000)
        precondition(no.why == .error && !no.sent && no.turns == 0 && no.seconds == Double(rig.clock.nowMs) / 1_000 && rig.clock.nowMs < 5_000, "\(no)")
        precondition(rig.cannot.isEmpty && rig.waysLeft == 0)

        for end in [{ (rig: Fixture) in rig.center.mode(for: rig.host.made!)?.end() }, { $0.center.stop() }] {
            let (rig, run, _) = await asked(9_000)
            await pass(rig, 1_000)
            end(rig)
            let ended = await run.value
            precondition(ended.why != .error && rig.mac.waiting == 1, "\(ended)")
            for _ in 0..<200 { rig.clock.advance(by: 50); await Task.yield() }
            await waitFor("it went out") { rig.host.made!.sends.count == 1 }
            precondition(rig.cannot.isEmpty && rig.waysLeft == 0)
        }
    }

    /// The Mac is back, and he asks again.
    static func theWakeAfterALostQuestion() async {
        let (rig, run, _) = await asked(never)
        _ = await end(of: run, rig, within: 20_000)
        rig.mac.takes = [:]
        let from = rig.clock.nowMs
        let second = rig.run(earcon: true)
        await pass(rig, 1_000) { rig.center.session?.state == .listening }
        await rig.say("prometheus how many bones are in the human hand")
        precondition(rig.host.made!.sends.map(\.text) == ["how many bones are in the human hand"] && rig.center.session?.state == .waiting)
        rig.center.stop()
        let done = await second.value
        precondition(done.sent && done.turns == 1 && done.seconds == Double(rig.clock.nowMs - from) / 1_000)
        precondition(rig.heard.count == 2 && rig.cannot.count == 1 && rig.waysLeft == 1)
        checkNothingIsLeft(rig, "after both")
    }

    /// The Mac has his question, and then not even its keepalive comes any more. The request for the sound gives up after 45 s,
    /// and more tries only make him wait longer, so there are none. One that fails at once is tried again, as before. Either way he
    /// hears in the end that the Mac is gone, and it does not say that he ended it.
    static func theMacGoesSilentInAReply() async {
        for (code, tries) in [(URLError.Code.timedOut, 1), (.networkConnectionLost, 5)] {
            let (rig, run, _) = await asked(50)
            await pass(rig, 1_000)
            precondition(rig.host.made!.sends.count == 1 && rig.center.session?.state == .waiting)
            let transport = rig.transports[0], from = rig.clock.nowMs
            for _ in 0..<tries {
                precondition(rig.result == nil && rig.cannot.isEmpty, "\(code) after \(transport.calls("audio").count) tries")
                transport.stream?.finish(throwing: URLError(code))
                await pass(rig, 5_000) { rig.result != nil }
            }
            let over = await end(of: run, rig, within: 1_000)
            precondition(over.why == .error && over.turns == 1 && over.sent, "\(code): \(over)")
            precondition(transport.calls("audio").count == tries && (tries > 1 || rig.clock.nowMs - from < 1_000), "\(code): \(transport.calls("audio"))")
            precondition(rig.cannot.count == 1 && rig.waysLeft == 1, "he hears it, and the next wake gets a new connection")
            checkNothingIsLeft(rig, "\(code)")
        }

        // Started from a screen it goes on trying: he sees it there.
        let screen = Rig()
        await screen.start()
        screen.transport.stream?.finish(throwing: URLError(.timedOut))
        await waitFor("the next try") { screen.clock.advance(by: 100); return screen.transport.calls("audio").count == 2 }
        precondition(screen.session.state.isActive)
        screen.session.end()
    }

    /// The chat has the reply, and the Mac ends the turn without a frame of sound (`turn_end`). He hears the two falling notes at
    /// once, with his setting. The Mac did answer, so the connection to it stays.
    static func theMacCannotSayTheReply() async {
        let end = VoiceDemoStream.frame(type: 1, payload: Data(#"{"type":"turn_end","turn_id":"turn_a"}"#.utf8))
        for earcon in [true, false] {
            let (rig, run, _) = await asked(50, earcon: earcon)
            await pass(rig, 1_000)
            let chat = rig.host.made!, from = rig.clock.nowMs
            precondition(chat.sends.count == 1 && rig.center.session?.state == .waiting)
            chat.replyHasText = true
            rig.transports[0].stream?.yield(end)
            let over = await Self.end(of: run, rig, within: 1_000)
            precondition(over.why == .noAudio && over.turns == 1 && over.sent, "\(over)")
            precondition(rig.soundsAt.dropFirst().allSatisfy { $0 - from <= 100 } && rig.cannot.count == (earcon ? 1 : 0), "\(rig.soundsAt), from \(from)")
            precondition(rig.waysLeft == 0 && chat.stops == 0 && chat.runningTurnID == "turn_a", "the turn goes on in the chat")
            checkNothingIsLeft(rig, "no sound of the reply")
        }
    }

    /// What counts as the words of a reply in the real chat: those after his last message.
    static func theWordsOfAReply(_ chat: ChatModel) {
        let before = chat.items
        func row(_ kind: ChatItem.Kind, _ text: String) -> ChatItem { ChatItem(id: UUID().uuidString, kind: kind, text: text) }
        for (rows, has) in [([], false), ([row(.assistant, "Hello.")], false), ([row(.user, "Hi"), row(.assistant, "Hello.")], true),
                            ([row(.user, "Hi"), row(.assistant, "Hello."), row(.user, "What time is it?")], false),
                            ([row(.user, "Hi"), row(.tools, ""), row(.notice, "Stopped.")], false), ([row(.user, "Hi"), row(.assistant, " \n")], false),
                            ([row(.user, "Hi"), row(.assistant, "[SILENT]")], false),
                            ([row(.user, "Hi"), row(.assistant, "Let me look."), row(.tools, ""), row(.assistant, "")], true)] {
            chat.items = rows
            precondition(chat.replyHasText == has, "\(rows.map { "\($0.kind): \($0.text)" })")
        }
        chat.items = before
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
        await waitFor("its first words") { pinned.replyHasText }
        await pinned.stop()
        theWordsOfAReply(pinned)
        try await theRealChatsTakeItBack(app, await app.voiceChat(new) as! ChatModel, voice.id, sends)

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

    /// The Mac does not take what he said, and nobody waits any longer. It is not sent again when the chat is opened, as a
    /// send that was not confirmed otherwise is. His words are in the message box, beside what he had typed.
    static func theRealChatsTakeItBack(_ app: AppModel, _ chat: ChatModel, _ voice: String, _ sends: () -> [VoiceDemoBridge.Request]) async throws {
        /// How often the Mac was sent these words. It keeps its last 64 requests.
        func copies(_ words: String) -> Int {
            sends().filter { ((try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any])?["text"] as? String == words }.count
        }
        /// Hands the words over, gives up while the Mac is silent, and opens the chat when it is back.
        func lose(_ words: String, in chat: ChatModel, asked: () -> Bool) async {
            VoiceDemoBridge.takesNothing = true
            let turn = Task { await chat.sendVoiceTurn(words, voiceSession: voice, timing: nil) }
            await waitFor("the Mac was asked", asked)
            precondition(chat.isRunning)
            turn.cancel()
            let sent = await turn.value
            VoiceDemoBridge.takesNothing = false
            precondition(!sent && !chat.isRunning && !chat.hasUnconfirmedSend && chat.runPhase == .idle,
                         "\(words): \(chat.runPhase), \(sent), \(chat.error ?? "no error")")
            let before = copies(words)
            await chat.load(quiet: true)
            chat.outboxWake()
            try? await Task.sleep(for: .milliseconds(400))
            precondition(copies(words) == before && !chat.isRunning, "it went out later")
            precondition(!chat.items.contains { $0.kind == .user && $0.text == words }, "and the chat does not say that it did")
        }
        await waitFor("a chat of its own, at rest: \(String(describing: chat.place)), \(chat.runPhase), \(chat.draft)") {
            chat.place != nil && chat.runPhase == .idle && chat.composerIsBlank
        }
        chat.draft = "typed before"
        await lose("how many bones are in the human hand", in: chat) { copies("how many bones are in the human hand") == 1 }
        precondition(chat.draft == "typed before" && chat.pastedTexts.map(\.text) == ["how many bones are in the human hand"], "\(chat.draft), \(chat.pastedTexts)")
        chat.pastedTexts = []
        chat.draft = ""
        await lose("is it raining in london", in: chat) { copies("is it raining in london") == 1 }
        precondition(chat.draft == "is it raining in london" && chat.pastedTexts.isEmpty, chat.draft)

        // A new chat, which the Mac did not even make. What he had typed there is sent or gone by now.
        let new = app.chat(for: ChatRef(profile: chat.profile, sessionId: nil))
        precondition(new.place == nil && new.runPhase == .idle)
        new.draft = ""
        await lose("what is on my list", in: new) { VoiceDemoBridge.recorded.suffix(2).contains { $0.path == "/m/chat/\(chat.profile)/new" } }
        precondition(new.draft == "what is on my list" && new.place == nil, new.draft)
        new.draft = ""

        // The Mac is back: the next one goes out, and only that.
        chat.draft = ""
        let sent = await chat.sendVoiceTurn("and tomorrow", voiceSession: voice, timing: nil)
        precondition(sent && copies("and tomorrow") == 1 && copies("is it raining in london") == 1 && copies("what is on my list") == 0)
        await chat.stop()
    }

    // MARK: fakes

    @MainActor final class FakeHost: VoiceConversationHost {
        var voiceAccount: String? = "mac"
        var bots = ["default", "career"]
        var made: FakeChat? = FakeChat()
        var asked: [VoicePlace] = []
        var during: (() -> Void)?
        var mac: SlowMac?
        func voiceBots() async -> [String] { (try? await mac?.answer("bots")) == nil && mac != nil ? [] : bots }
        func voiceChat(_ place: VoicePlace) async -> VoiceChat? {
            asked.append(place)
            during?()
            do { try await mac?.answer("chat") } catch { return nil }
            return made
        }
        func lastTurn(_ place: VoicePlace) -> Date? { nil }
    }

    /// The Mac at the other end of each request: how long it takes for what, and what it refuses. A request that is given up
    /// ends at once, as URLSession's do.
    @MainActor final class SlowMac {
        let clock: ManualClock
        var takes: [String: Int] = [:]
        var refuses: String?
        var failsVoice: Error?
        /// Runs at every request, before anything else.
        var asking: (() -> Void)?
        private var asked: [UUID: CheckedContinuation<Void, Error>] = [:]
        /// How many requests wait for an answer.
        var waiting: Int { asked.count }
        init(_ clock: ManualClock) { self.clock = clock }

        func answer(_ what: String) async throws {
            asking?()
            if refuses == what { throw URLError(.cannotConnectToHost) }
            if what == "voice", let failsVoice { throw failsVoice }
            guard let ms = takes[what] else { return }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { return done.resume(throwing: URLError(.cancelled)) }
                    asked[id] = done
                    if ms != never { _ = clock.schedule(afterMs: ms) { [self] in asked.removeValue(forKey: id)?.resume() } }
                }
            } onCancel: {
                Task { @MainActor in asked.removeValue(forKey: id)?.resume(throwing: URLError(.cancelled)) }
            }
        }
    }

    /// Takes its time to load, on the same clock.
    @MainActor final class SlowModels: VoiceRecognizer {
        let base: ScriptedVoiceRecognizer, clock: ManualClock, ms: Int
        private(set) var loading = false
        init(_ base: ScriptedVoiceRecognizer, _ clock: ManualClock, _ ms: Int) { (self.base, self.clock, self.ms) = (base, clock, ms) }
        var onEvent: ((VoiceRecognizerEvent) -> Void)? {
            get { base.onEvent }
            set { base.onEvent = newValue }
        }
        func prepare(progress: @escaping @MainActor (Double) -> Void) async throws {
            loading = true
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                _ = clock.schedule(afterMs: ms) { [self] in loading = false; done.resume() }
            }
            try await base.prepare(progress: progress)
        }
        func start() { base.start() }
        nonisolated func feed(_ samples: [Float]) {}
        func finishUtterance() { base.finishUtterance() }
        func reset() { base.reset() }
        func stop() { base.stop() }
    }

    @MainActor final class Fixture {
        let host = FakeHost()
        let chats = VoiceConversationChats(defaults: freshDefaults())
        var features: [String]? = ["voice_v1"]
        var installed = true, ready = true, gone = false
        var now = noon
        var audio: [FakeAudio] = [], clocks: [ManualClock] = [], recognizers: [ScriptedVoiceRecognizer] = []
        var transports: [FakeTransport] = []
        var input: AsyncStream<[Float]>.Continuation?
        var whenMade: (() -> Void)?
        /// The conversation's own clock. With `oneClock` its sessions are on it too, so all times are from one wake.
        let clock = ManualClock()
        let oneClock: Bool
        lazy var mac = SlowMac(clock)
        var modelsMs = 0, models: SlowModels?
        /// Nobody has anything to do before the clock goes on: the Mac is asked, the models load, he is listened to, the sound
        /// plays, or it is all over.
        var atRest: Bool {
            let waits = switch center.session?.state { case .listening, .waiting, .hearing: true default: false }
            return result != nil || mac.waiting > 0 || models?.loading == true || waits || sounds.contains(where: \.hasQueuedAudio)
        }
        /// The players of the short sounds, when each was made, and how many bytes of sound they had when the Mac was first
        /// asked for something.
        var sounds: [FakeAudio] = [], soundsAt: [Int] = [], soundsHold = false, soundsFail = false
        var atFirstRequest: Int?
        /// Those that said "I heard you", and those that said that the Mac can't be reached.
        var heard: [FakeAudio] { sounds.filter { $0.given == [VoiceEarcon.pcm] } }
        var cannot: [FakeAudio] { sounds.filter { $0.given == [VoiceEarcon.cannotPCM] } }
        /// How often the app was told that a connection brought no answer.
        var waysLeft = 0
        var result: StandbyConversationResult?
        private nonisolated let lock = NSLock()
        private nonisolated(unsafe) var open = 0
        nonisolated var streamsOpen: Int { lock.withLock { open } }

        init(oneClock: Bool = false) {
            self.oneClock = oneClock
            host.mac = mac
            host.made?.taking = { [mac] in try await mac.answer("send") }
            mac.asking = { [unowned self] in atFirstRequest = atFirstRequest ?? sounds.reduce(0) { $0 + $1.queuedBytes } }
        }

        lazy var center = VoiceCenter(makeMode: { [unowned self] _ in
            VoiceMode(make: { [unowned self] chat, drafts in
                let player = FakeAudio(), clock = oneClock ? self.clock : ManualClock(), recognizer = ScriptedVoiceRecognizer()
                let transport = FakeTransport()
                transport.creating = { [mac] in try await mac.answer("voice") }
                transports.append(transport)
                audio.append(player)
                clocks.append(clock)
                recognizers.append(recognizer)
                whenMade?()
                if modelsMs > 0 { models = SlowModels(recognizer, clock, modelsMs) }
                return VoiceSession(chat: chat, dependencies: VoiceSessionDependencies(
                    transport: transport, audio: player, recognizer: models ?? recognizer,
                    clock: clock, talkMode: .holdToTalk, drafts: drafts))
            }, modelsInstalled: { [unowned self] in installed })
        }, readCapabilities: { [unowned self] in
            try await mac.answer("features")
            guard let features else { throw URLError(.timedOut) }
            return BridgeCapabilities(features: features, deviceID: "test", manageDevices: false)
        }, standbyReady: { [unowned self] _ in ready },
           conversations: VoiceConversationSetup(host: { [unowned self] in gone ? nil : host }, chats: chats,
                                                 phrases: { ["Hey Prometheus"] }, now: { [unowned self] in now },
                                                 clock: { [clock] in clock }, macSilent: { [unowned self] in waysLeft += 1 }, player: { [unowned self] in
            let player = FakeAudio()
            player.holdsQueue = soundsHold
            if soundsFail { player.startError = CocoaError(.featureUnsupported) }
            sounds.append(player)
            soundsAt.append(clock.nowMs)
            return player
        }))

        func run(earcon: Bool = false) -> Task<StandbyConversationResult, Never> {
            result = nil
            return Task {
                let (audio, input) = AsyncStream.makeStream(of: [Float].self)
                self.input = input
                lock.withLock { open += 1 }
                input.onTermination = { [self] _ in lock.withLock { open -= 1 } }
                let result = await center.runStandbyConversation(StandbyConversationRequest(audio: audio, earcon: earcon))
                self.result = result
                return result
            }
        }

        /// He talks straight on after the phrase, and stops. The Mac takes it.
        func say(_ words: String) async {
            let before = host.made?.sends.count ?? 0
            await ask(words)
            await waitFor("it went out") { host.made?.sends.count == before + 1 }
            await center.session?.settle()
        }

        /// The same, and it is handed over to be sent. What the Mac makes of that comes later.
        func ask(_ words: String) async {
            let clock = clocks.last!, recognizer = recognizers.last!
            for _ in 0..<5 { clock.advance(by: 256); recognizer.emit(.activity(voiced: true, durationMs: 256)) }
            recognizer.emit(.partial(words))
            recognizer.willHear(words)
            for _ in 0..<6 { clock.advance(by: 256); recognizer.emit(.activity(voiced: false, durationMs: 256)) }
            for _ in 0..<20 { await Task.yield() }
        }
    }
}
