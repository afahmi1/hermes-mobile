import Foundation
import Observation

/// The app's one voice mode. A chat screen can come and go without owning the underlying conversation.
@MainActor @Observable
final class VoiceCenter {
    enum Origin { case screen, standby }

    private struct Owner {
        let chat: VoiceChat
        let origin: Origin
        let mode: VoiceMode
    }

    private var owner: Owner?
    private(set) var available = false
    private(set) var draftsListed = false
    @ObservationIgnored private var capabilityRead: Task<BridgeCapabilities?, Never>?
    /// A new one each time voice starts or stops: a conversation that still waits for the Mac then has nothing to wait for.
    @ObservationIgnored private var startRequest = UUID() { didSet { macTime?.giveUp() } }
    @ObservationIgnored private var macTime: VoiceMacTime?
    @ObservationIgnored private let makeMode: (Origin) -> VoiceMode
    @ObservationIgnored private let readCapabilities: () async throws -> BridgeCapabilities
    @ObservationIgnored private let standbyReady: (VoiceChat) -> Bool
    @ObservationIgnored private let conversations: VoiceConversationSetup?

    init(makeMode: @escaping (Origin) -> VoiceMode,
         readCapabilities: @escaping () async throws -> BridgeCapabilities,
         standbyReady: @escaping (VoiceChat) -> Bool,
         conversations: VoiceConversationSetup? = nil) {
        self.makeMode = makeMode
        self.readCapabilities = readCapabilities
        self.standbyReady = standbyReady
        self.conversations = conversations
    }

    var session: VoiceSession? { owner?.mode.session }
    var origin: Origin? { session == nil ? nil : owner?.origin }

    /// The bar, notice and download question belong to this chat only. The same ChatModel is used when an
    /// existing chat opens or a draft acquires its server ID.
    func mode(for chat: VoiceChat) -> VoiceMode? { owner?.chat === chat ? owner?.mode : nil }

    func refreshCapabilities() async {
        let request = capabilityRead ?? Task { [readCapabilities] in try? await readCapabilities() }
        capabilityRead = request
        let caps = await request.value
        guard capabilityRead == request else { return }  // already published, or the gateway changed
        capabilityRead = nil
        publish(caps)
    }

    private func publish(_ caps: BridgeCapabilities?) {
        available = caps?.voice == true
        draftsListed = caps?.voiceDrafts == true
        owner?.mode.draftsListed = draftsListed
    }

    func beginFromScreen(_ chat: VoiceChat) {
        startRequest = UUID()
        if let current = mode(for: chat), current.isOn || current.askingToDownload { return }
        let mode = makeMode(.screen)
        replaceOwner(chat, origin: .screen, mode: mode)
        mode.begin(chat)
    }

    /// Headless callers do not ask permission or offer a download. Only a ready start replaces current voice.
    @discardableResult func beginFromStandby(_ chat: VoiceChat) async -> Bool {
        let request = UUID()
        startRequest = request
        await refreshCapabilities()
        guard !Task.isCancelled, request == startRequest, available, standbyReady(chat) else { return false }
        let mode = makeMode(.standby)
        guard mode.modelsReady else { return false }
        replaceOwner(chat, origin: .standby, mode: mode)
        mode.begin(chat, offerDownload: false)
        return mode.isOn
    }

    func chatDidDisappear(_ chat: VoiceChat) {
        guard owner?.origin == .screen, owner?.chat === chat else { return }
        clearOwner()
    }

    func appBecameActive() { session?.appBecameActive() }
    func appEnteredBackground() { session?.appEnteredBackground() }

    func stop() {
        startRequest = UUID()
        clearOwner(why: .interrupted)
    }

    /// Standby gives the microphone up: whoever borrows its session stops first (docs/voice/STANDBY.md, section 4), and a
    /// conversation whose chat is still being found does not begin. A question about the download stays.
    func standbyLetsGo() {
        startRequest = UUID()
        if session != nil { stop() }
    }

    func gatewayWillChange() {
        stop()
        capabilityRead?.cancel()
        capabilityRead = nil
        available = false
        draftsListed = false
    }

    private func replaceOwner(_ chat: VoiceChat, origin: Origin, mode: VoiceMode) {
        clearOwner()
        mode.draftsListed = draftsListed
        owner = Owner(chat: chat, origin: origin, mode: mode)
    }

    /// `why` is what a conversation from Standby reports. By default he started voice somewhere else, or left.
    private func clearOwner(why: StandbyConversationResult.Why = .user) {
        let previous = owner?.mode
        owner = nil
        previous?.declineDownload()
        previous?.end(why: why)
    }
}

// MARK: conversations from Standby (docs/voice/STANDBY.md, section 8)

/// What a conversation needs of the app. `AppModel` is the real one (VoiceChatAdapter.swift). No view is involved.
@MainActor
protocol VoiceConversationHost: AnyObject {
    /// This sign-in. What is remembered for one is not used by another.
    var voiceAccount: String? { get }
    /// The bots' ids, asked from the Mac if this phone does not have them yet. None when signed out or out of reach.
    func voiceBots() async -> [String]
    /// The chat at a place, ready to be talked in; a new one when the place has no session. Nil when it can't be made.
    func voiceChat(_ place: VoicePlace) async -> VoiceChat?
    /// When the last turn this phone knows of in that chat began; now, while one runs there.
    func lastTurn(_ place: VoicePlace) -> Date?
}

struct VoiceConversationSetup {
    var host: @MainActor () -> VoiceConversationHost?
    var chats = VoiceConversationChats()
    /// The wake phrase and the spellings he taught it: they stay out of his first message.
    var phrases: () -> [String] = {
        let saved = UserDefaults.standard
        return [saved.string(forKey: "hm.standby.phrase") ?? "Hey Prometheus"] + (saved.stringArray(forKey: "hm.standby.variants") ?? [])
    }
    var limits = VoiceConversationLimits()
    var now: () -> Date = { Date() }
    /// Counts the Mac's time and how long it all took. One per conversation.
    var clock: @MainActor () -> VoiceClock = { SystemVoiceClock() }
    /// The Mac's time ran out without an answer. The connection to it may be dead, and the next wake must not get it again.
    var macSilent: @MainActor () -> Void = {}
    /// A player for "I heard you" and for "but I can't": at those moments there is no session to play them. Nil: no sound can
    /// be made now.
    var player: @MainActor () -> VoiceAudio? = { nil }
}

/// Which chat Standby talks in, and the new one it made last. The settings screen writes `setting`.
struct VoiceConversationChats {
    /// A new chat goes on for this long after its last turn. Then the next conversation starts another.
    static let reuseFor: TimeInterval = 15 * 60
    private static let key = "hm.standby.chat"

    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// `new`, or one chat as `<bot>/<session>`, the form `ChatRef.id` has.
    var setting: String {
        get { defaults.string(forKey: Self.key) ?? "new" }
        nonmutating set { defaults.set(newValue, forKey: Self.key) }
    }

    /// The chat he picked; nil when each conversation may start a new one.
    var pinned: VoicePlace? {
        guard let slash = setting.firstIndex(of: "/") else { return nil }
        return VoicePlace(bot: String(setting[..<slash]), session: String(setting[setting.index(after: slash)...]))
    }

    /// Where the next conversation goes. Nil when the Mac has no bots, or no longer the picked chat's.
    func place(bots: [String], account: String?, now: Date, lastTurn: (VoicePlace) -> Date?) -> VoicePlace? {
        if let pinned { return bots.contains(pinned.bot) && pinned.session?.isEmpty == false ? pinned : nil }
        guard let bot = bots.contains("default") ? "default" : bots.first else { return nil }
        if let (place, at) = recent(account), place.bot == bot {
            let age = now.timeIntervalSince(max(at, lastTurn(place) ?? at))
            if (0...Self.reuseFor).contains(age) { return place }
        }
        return VoicePlace(bot: bot, session: nil)
    }

    /// Kept under the sign-in, so signing out forgets it (`DevicePreferences`).
    func remember(_ place: VoicePlace, account: String?, at: Date) {
        guard let account, let session = place.session else { return }
        defaults.set([place.bot, session, String(at.timeIntervalSince1970)], forKey: Self.recentKey(account))
    }

    private func recent(_ account: String?) -> (VoicePlace, Date)? {
        guard let account, let saved = defaults.stringArray(forKey: Self.recentKey(account)), saved.count == 3,
              let seconds = Double(saved[2]) else { return nil }
        return (VoicePlace(bot: saved[0], session: saved[1]), Date(timeIntervalSince1970: seconds))
    }

    private static func recentKey(_ account: String) -> String { "device." + account + ".standby.recentChat" }
}

/// What the Mac may still take before a conversation listens (`VoiceConversationLimits.macMs`), all requests together. It
/// runs only while one of them is out.
@MainActor
final class VoiceMacTime {
    struct Over: LocalizedError { let errorDescription: String? = "The Mac did not answer in time." }

    private let clock: VoiceClock
    /// What to do when the Mac gives no answer.
    let silent: @MainActor () -> Void
    private var leftMs: Int
    private var end: (@MainActor (Error) -> Void)?

    /// `silent` runs when the time is up and a request is still out.
    init(ms: Int, clock: VoiceClock, silent: @escaping @MainActor () -> Void) { (leftMs, self.clock, self.silent) = (ms, clock, silent) }

    /// The Mac's answer. Throws `Over` when it does not come in time. The request is then cancelled, and so it is when the
    /// waiting task is cancelled. Nobody waits for one that does not listen to that.
    func spend<Answer>(_ ask: @escaping @MainActor () async throws -> Answer) async throws -> Answer {
        guard leftMs > 0 else { throw Over() }
        let began = clock.nowMs, request = Task { @MainActor in try await ask() }
        defer { leftMs -= clock.nowMs - began; end = nil }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Answer, Error>) in
                var waiting: CheckedContinuation<Answer, Error>? = done, timer: VoiceTimer?
                @MainActor func finish(_ result: Result<Answer, Error>) {
                    timer?.cancel()
                    waiting?.resume(with: result)
                    waiting = nil
                }
                @MainActor func stop(_ error: Error) {
                    request.cancel()
                    finish(.failure(error))
                }
                end = stop
                timer = clock.schedule(afterMs: leftMs) { [silent] in
                    stop(Over())
                    silent()
                }
                Task { @MainActor in finish(await request.result) }
            }
        } onCancel: {
            Task { @MainActor in giveUp() }
        }
    }

    /// Somebody else took over: nobody needs the answer any more.
    func giveUp() { end?(CancellationError()) }
}

extension VoiceCenter {
    /// Runs one hands-free conversation in the Standby target chat and returns when it is over. Cancelling the task that
    /// waits here ends it. A second one while the first runs is for the caller to refuse.
    /// `seconds` in the result is all of it, from the wake.
    func runStandbyConversation(_ request: StandbyConversationRequest) async -> StandbyConversationResult {
        guard let conversations else { return .notReady }
        let clock = conversations.clock(), woke = clock.nowMs, wake = UUID()
        let mac = VoiceMacTime(ms: conversations.limits.macMs, clock: clock, silent: conversations.macSilent)
        let talk = VoiceConversation(request, phrases: conversations.phrases(), limits: conversations.limits, mac: mac)
        startRequest = wake
        macTime = mac
        func current() -> Bool { !Task.isCancelled && wake == startRequest }
        // "I heard you" waits for nothing: the Mac can take seconds and so can the models, and he would say it again.
        if request.earcon, current(), canStart(conversations) {
            talk.sound = VoiceSound(VoiceEarcon.pcm, on: conversations.player(), clock)
        }
        defer { talk.sound?.stop() }
        if let sound = talk.sound {
            #if DEBUG && targetEnvironment(simulator) && os(iOS) && canImport(FluidAudio)
            HMStandbyJoinedProbe.log("sound", ["ms": clock.nowMs - woke])
            #endif
            Task { await sound.toEnd() }  // its player goes then, however long the rest takes
        }
        var result = await withTaskCancellationHandler {
            await converse(talk, conversations, mac, current: current)
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.owner?.mode.conversation === talk else { return }
                self.stop()
            }
        }
        // Not when he started voice himself, changed the Mac or turned Standby off meanwhile: he knows, and then no sound of
        // ours belongs there.
        if result.why == .notReady || result.why == .noAudio || talk.macSilent, request.earcon, current() {
            await talk.sound?.toEnd(while: current)  // it can be known before the first sound is over
            if current() { await VoiceSound(VoiceEarcon.cannotPCM, on: conversations.player(), clock)?.toEnd(while: current) }
        }
        result.seconds = Double(clock.nowMs - woke) / 1_000
        return result
    }

    /// What this phone knows by itself. Without it no conversation starts, whatever the Mac says.
    private func canStart(_ setup: VoiceConversationSetup) -> Bool {
        setup.host()?.voiceAccount != nil && makeMode(.standby).modelsReady
    }

    /// The chat Standby talks in now. "Talk to Hermes" opens the same one.
    func conversationPlace() async -> VoicePlace? {
        guard let conversations, let host = conversations.host() else { return nil }
        let bots = await host.voiceBots()
        return conversations.chats.place(bots: bots, account: host.voiceAccount, now: conversations.now(), lastTurn: host.lastTurn)
    }

    private func converse(_ talk: VoiceConversation, _ setup: VoiceConversationSetup, _ mac: VoiceMacTime,
                          current: () -> Bool) async -> StandbyConversationResult {
        // Asked anew for each wake: a read a screen started can be one that hangs since the Mac went away, and giving this one
        // up must not take the answer from that screen.
        guard let caps = try? await mac.spend({ [readCapabilities] in try await readCapabilities() }), current() else { return .notReady }
        publish(caps)
        // Nothing is made, on the phone or on the Mac, before it is clear that a conversation can start.
        guard available, let host = setup.host() else { return .notReady }
        let account = host.voiceAccount, mode = makeMode(.standby)
        guard mode.modelsReady, let place = try? await mac.spend({ await self.conversationPlace() }), current(),
              let chat = try? await mac.spend({ await host.voiceChat(place) }), current(), standbyReady(chat) else { return .notReady }
        mode.conversation = talk
        let result = await withCheckedContinuation { (done: CheckedContinuation<StandbyConversationResult, Never>) in
            mode.onFinished = { done.resume(returning: $0.conversationResult ?? .notReady) }
            replaceOwner(chat, origin: .standby, mode: mode)
            mode.begin(chat, offerDownload: false)
            if !mode.isOn {  // the models went away in between
                mode.onFinished = nil
                done.resume(returning: .notReady)
            }
        }
        if result.sent, setup.chats.pinned == nil, let made = chat.place { setup.chats.remember(made, account: account, at: setup.now()) }
        return result
    }
}
