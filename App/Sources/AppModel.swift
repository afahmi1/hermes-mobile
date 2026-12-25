import Foundation
import Observation
import SwiftUI

/// Identifies a chat screen: an existing session, or a draft that becomes one on first send.
struct ChatRef: Hashable, Identifiable {
    let profile: String
    var sessionId: String?
    let draft: UUID
    /// A new chat started from one of Hermes's own Projects: the Mac starts it in that project's folder.
    var startIn: String? = nil

    init(profile: String, sessionId: String?, startIn: String? = nil) {
        self.profile = profile
        self.sessionId = sessionId
        self.draft = UUID()
        self.startIn = sessionId == nil ? startIn : nil
    }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    var id: String { sessionId.map { "\(profile)/\($0)" } ?? "draft/\(draft.uuidString)" }
}

/// One 401 is not proof the sign-in is gone: a bridge under load has answered 401 for a moment while it
/// couldn't read its device registry. Before the saved login is forgotten, a second cheap request checks
/// again after a short pause; only a second 401 counts. A burst of 401s shares one check.
@MainActor
final class SessionRecheck {
    private var running: Task<Bool, Never>?
    private let delay: Duration
    init(delay: Duration = .milliseconds(1500)) { self.delay = delay }

    var isChecking: Bool { running != nil }

    /// True only when `probe` also fails with 401. Success, a 503 "busy", a timeout or no network are all
    /// "not proven", and keep the person signed in.
    func confirmExpired(_ probe: @escaping @Sendable () async throws -> Void) async -> Bool {
        if let running { return await running.value }
        let delay = delay
        let task = Task<Bool, Never> {
            try? await Task.sleep(for: delay)
            do {
                try await probe()
                return false
            } catch APIError.http(401, _) {
                return true
            } catch {
                return false
            }
        }
        running = task
        let expired = await task.value
        if running == task { running = nil }
        return expired
    }
}

@MainActor @Observable
final class AppModel {
    var signedIn = API.shared.isSignedIn
    private(set) var gatewaySession = UUID()
    #if os(iOS) && canImport(FluidAudio)
    let voiceCenter = VoiceCenter.app()
    /// The wake phrase (docs/voice/STANDBY.md). Does nothing until he turns it on.
    @ObservationIgnored private(set) lazy var standby = StandbyCenter.app(for: self)
    #endif
    private let accounts: SavedGateways
    private(set) var savedGateways: [URL]
    var inboxPath: [ChatRef] = []
    var bots: [Bot] = []
    private(set) var botsLoaded = false
    @ObservationIgnored private var botRequest = UUID()
    var health: HealthInfo?
    var checkedConnection = false
    var lastHealthCheck: Date?
    var healthFailure: String?
    var needsLogin = false
    private var healthRequest = UUID()
    /// The Mac's status dashboard data, polled for the app's lifetime (see StatusModel.poll).
    let status = StatusModel()
    var loadError: String?
    @ObservationIgnored var inboxes: [String: InboxSnapshot] = [:]
    var inboxAccount: String? { Self.currentAccount }
    static var currentAccount: String? { API.shared.accountID }
    /// Where this gateway's unsent drafts live. Keyed by the gateway's address, not the sign-in: signing out and in
    /// again, an expired login or re-pairing with a new token all find the same drafts.
    var draftAccount: String? { API.shared.baseURL.map { ComposerDisk.shared.key(for: $0) } }
    /// Drafts an older build saved under a sign-in that can't be matched to one Mac (several gateways saved).
    /// Settings offers to move them into the current gateway or delete them.
    private(set) var recoverableDrafts: [ComposerDisk.Orphan] = []

    func inboxKey(profile: String?, filter: String) -> String? {
        inboxAccount.map { [$0, profile ?? "*", filter].joined(separator: "|") }
    }
    /// Live provider model catalog, per account + profile (TTL, coalesced, cadence-bounded refresh).
    let catalogStore = ModelCatalogStore(currentAccount: { AppModel.currentAccount }) { scope, fetch in
        try await API.shared.catalog(profile: scope.profile, fetch: fetch)
    }
    func catalogScope(_ profile: String) -> CatalogScope? { inboxAccount.map { CatalogScope(account: $0, profile: profile) } }
    @ObservationIgnored private var chats: [String: ChatModel] = [:]
    @ObservationIgnored private var recentChatKeys: [String] = []
    @ObservationIgnored private var newChats: [String: ChatModel] = [:]
    private let visibleChats = NSMapTable<NSString, ChatModel>.strongToWeakObjects()


    init(accounts: SavedGateways = API.accounts) {
        self.accounts = accounts
        savedGateways = DemoMode.isOn ? [] : accounts.servers
        #if DEBUG
        // Simulator / automation hook (debug builds only): `-HMServer <url> -HMToken <token>` signs in
        // without a password. Tokens come from `hermes_mobile_bridge.py --issue-token <name>` on the Mac.
        let d = UserDefaults.standard
        let env = ProcessInfo.processInfo.environment
        if !DemoMode.isOn, let s = env["HMServer"] ?? d.string(forKey: "HMServer"), let url = URL(string: s),
           let t = env["HMToken"] ?? d.string(forKey: "HMToken"), !t.isEmpty {
            if let origin = SavedGateways.origin(url) {
                let login = GatewayLogin(server: origin, token: t)
                #if targetEnvironment(simulator)
                // An unsigned simulator can use its injected launch credentials in memory.
                API.activate(login)
                signedIn = true
                #else
                if accounts.remember(login) { API.activate(login); signedIn = true }
                #endif
            }
        }
        // `-HMOpenChat <bot>/<session id>` opens that chat at launch, for screenshot QA with no taps.
        if signedIn, let open = env["HMOpenChat"] ?? d.string(forKey: "HMOpenChat"),
           let slash = open.firstIndex(of: "/") {
            let ref = ChatRef(profile: String(open[..<slash]), sessionId: String(open[open.index(after: slash)...]))
            // `-HMOpenChatAfter <ms>`: show the inbox first, then push the chat, the way a tap opens it.
            let after = d.integer(forKey: "HMOpenChatAfter")
            if after > 0 {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(after))
                    self?.inboxPath = [ref]
                    // `-HMOpenSequence <bot>/<sid>,<bot>/<sid>` with `-HMOpenEvery <ms>`: back out to the inbox and open
                    // each chat in turn (then the first again), the way you hop between chats.
                    if let seq = d.string(forKey: "HMOpenSequence") {
                        let every = max(d.integer(forKey: "HMOpenEvery"), 1500)
                        let refs = seq.split(separator: ",").compactMap { s -> ChatRef? in
                            guard let i = s.firstIndex(of: "/") else { return nil }
                            return ChatRef(profile: String(s[..<i]), sessionId: String(s[s.index(after: i)...]))
                        }
                        for (i, next) in (refs + [ref]).enumerated() {
                            try? await Task.sleep(for: .milliseconds(every))
                            self?.inboxPath = []
                            try? await Task.sleep(for: .milliseconds(900))
                            self?.inboxPath = [next]
                            #if DEBUG
                            for wait in [1500, 3500] {
                                try? await Task.sleep(for: .milliseconds(wait == 1500 ? 1500 : 2000))
                                DebugShot.window("seq\(i + 2)-\(wait)")
                            }
                            #endif
                        }
                        return
                    }
                    // `-HMShrinkAfter <ms>`: once the chat has landed, shrink its last 25 messages in place (same ids),
                    // the way a fresh page or measured rows come in shorter than the first layout. A list anchored
                    // wrong is left parked below its content.
                    let shrink = d.integer(forKey: "HMShrinkAfter")
                    guard shrink > 0, let self else { return }
                    try? await Task.sleep(for: .milliseconds(shrink))
                    let chat = self.chat(for: ref)
                    for i in chat.items.indices.suffix(25) where !chat.items[i].text.isEmpty { chat.items[i].text = "ok" }
                }
            } else {
                inboxPath = [ref]
            }
            if DemoMode.isOn {
                chat(for: ref).draft = DemoMode.draft ? "The layout looks good on paper." : ""
            }
        }
        #endif
        savedGateways = accounts.servers
        if DemoMode.isOn { return }
        DevicePreferences.migrate(account: inboxAccount)
        // Drafts older builds saved under a token (or any other sign-in) join this gateway's before a chat opens.
        adoptDrafts()
        if signedIn { Task { await learnBridge() } }
    }

    /// `prometheus://` links, so dictation keyboards (Hex, Zone) can bounce back here after recording and
    /// Shortcuts / the Action Button can start a chat:
    /// - `prometheus://` (or `/open`) only brings the app forward, keeping the chat and draft you were in.
    /// - `prometheus://chat/<bot>/<session>` opens that chat.
    /// - `prometheus://new/<bot>?text=…` opens a new chat with the text in its draft (nothing is sent).
    /// - `prometheus://share/<id>` takes what the Share extension just saved and opens its chat.
    func open(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "prometheus" else { return false }
        let parts = ([url.host ?? ""] + url.pathComponents.filter { $0 != "/" }).filter { !$0.isEmpty }
        if parts.first?.lowercased() == "share" {
            // Also while signed in to another saved gateway: the share's own gateway is switched to.
            Task { await takeShares(focus: parts.count >= 2 ? UUID(uuidString: parts[1]) : nil) }
            return true
        }
        guard signedIn else { return false }
        switch parts.first?.lowercased() {
        case nil, "open":
            return true
        case "chat" where parts.count >= 3:
            inboxPath = [ChatRef(profile: parts[1], sessionId: parts[2...].joined(separator: "/"))]
            return true
        case "new":
            let profile = parts.count >= 2 ? parts[1] : (bots.first?.id ?? "default")
            let ref = ChatRef(profile: profile, sessionId: nil)
            let text = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "text" }?.value ?? ""
            if !text.isEmpty {
                let chat = chat(for: ref)
                chat.draft = chat.draft.isEmpty ? text : chat.draft + "\n\n" + text
            }
            inboxPath = [ref]
            return true
        default:
            return false
        }
    }

    func bot(_ id: String) -> Bot? { bots.first { $0.id == id } }
    func botName(_ id: String) -> String { bot(id)?.name ?? id }

    func refreshBots() async {
        guard inboxAccount != nil else { return }
        let request = UUID()
        botRequest = request
        do {
            let latest = try await API.shared.bots()
            guard request == botRequest, !Task.isCancelled else { return }
            botsLoaded = true
            bots = latest
            loadError = nil
            publishShareDirectory()
        } catch {
            guard request == botRequest, !Task.isCancelled else { return }
            loadError = error.localizedDescription
            if case APIError.http(401, _) = error { sessionExpired() }
        }
    }

    /// The last 60 health checks (the app already makes one every 15 s): drawn as the Status heartbeat strip.
    /// Recorded from checks that happen anyway, so the strip costs no extra requests.
    private(set) var beats: [Beat] = []
    struct Beat: Equatable { let at: Date; let ms: Int?; let ok: Bool }

    private func beat(_ b: Beat) {
        beats.append(b)
        if beats.count > 60 { beats.removeFirst(beats.count - 60) }
    }

    func refreshHealth() async {
        let request = UUID()
        healthRequest = request
        let started = Date()
        do {
            let latest = try await API.shared.health()
            guard !Task.isCancelled, signedIn, request == healthRequest else { return }
            beat(Beat(at: Date(), ms: Int(Date().timeIntervalSince(started) * 1000), ok: latest.ok))
            // The Mac answered: anything waiting goes now, not at the end of a backoff.
            if latest.ok { ActionQueue.shared.wakeIfWaiting(); for (_, chat) in openChats { chat.outboxWake() } }
            health = latest
            lastHealthCheck = Date()
            healthFailure = nil
            needsLogin = false
        } catch {
            guard !Task.isCancelled, signedIn, request == healthRequest else { return }
            beat(Beat(at: Date(), ms: nil, ok: false))
            needsLogin = false
            if case APIError.http(401, _) = error { needsLogin = true }
            if let reason = error as? URLError, API.shared.baseURL?.host?.hasSuffix(".ts.net") == true {
                switch reason.code {
                case .cannotFindHost, .dnsLookupFailed:
                    healthFailure = "The phone couldn’t resolve this gateway’s Tailscale name. Check the saved address and tailnet connection."
                case .timedOut, .cannotConnectToHost:
                    healthFailure = "The private HTTPS endpoint didn’t answer. Check that the host is awake and its bridge is published on the saved port. An exit node is optional."
                default: healthFailure = error.localizedDescription
                }
            } else { healthFailure = error.localizedDescription }
        }
        checkedConnection = true
    }

    func catalog(for profile: String, refresh: Bool = false) async -> ModelCatalog? {
        guard let scope = catalogScope(profile) else { return nil }
        return refresh ? await catalogStore.refresh(scope) : await catalogStore.load(scope)
    }

    /// One live ChatModel per session, so a reply keeps streaming while you look at other chats.
    /// Chats this phone has open in memory, keyed "profile|session" (for the list's Input badge).
    var openChats: [(String, ChatModel)] {
        chats.values.compactMap { c in c.sessionId.map { (c.profile + "|" + $0, c) } }
    }

    /// Every chat the app opens in memory, for the Live Activity that follows its turns (AgentActivities.swift).
    static var chatOpened: ((ChatModel) -> Void)?

    func chat(for ref: ChatRef) -> ChatModel {
        let key = ref.id
        let unfinished = ref.startIn == nil ? newChats[ref.profile] : nil
        let chat = chats[key] ?? visibleChats.object(forKey: key as NSString)
            ?? (ref.sessionId == nil && unfinished?.sessionId == nil ? unfinished : nil)
            ?? ChatModel(profile: ref.profile, sessionId: ref.sessionId, app: self, draftID: ref.draft, startIn: ref.startIn)
        if recentChatKeys.last != key {
            recentChatKeys.removeAll { $0 == key }
            recentChatKeys.append(key)
        }
        chats[key] = chat
        if ref.sessionId == nil && chat.sessionId == nil && ref.startIn == nil { newChats[ref.profile] = chat }
        visibleChats.setObject(chat, forKey: key as NSString)
        Self.chatOpened?(chat)
        if recentChatKeys.count > 12 {
            for old in Array(recentChatKeys.dropLast(12)) {
                guard let candidate = chats[old], !candidate.isRunning else { continue }
                candidate.flushDraft()   // a draft waiting on its typing-pause save is written before the chat leaves memory
                guard candidate.canEvictDraft else { continue }
                chats.removeValue(forKey: old)
                recentChatKeys.removeAll { $0 == old }
            }
        }
        return chat
    }

    func adopt(_ chat: ChatModel, draftKey: String) {
        guard visibleChats.object(forKey: draftKey as NSString) === chat, let sid = chat.sessionId else { return }
        if newChats[chat.profile] === chat { newChats.removeValue(forKey: chat.profile) }
        let key = "\(chat.profile)/\(sid)"
        chats[key] = chat
        visibleChats.setObject(chat, forKey: key as NSString)
        if !recentChatKeys.contains(key) { recentChatKeys.append(key) }
        visibleChats.setObject(chat, forKey: draftKey as NSString)
    }

    /// Retry every draft save that failed (phone locked, storage busy), then adopt any draft folder from another
    /// sign-in, then send the Mac's backup copies. Runs on foreground, unlock, network change and sign-in.
    func retryDraftStorage() {
        ComposerDisk.shared.retryUnsaved()
        for chat in Array(chats.values) + Array(newChats.values) { chat.retryDraftStorage() }
        adoptDrafts()
        DraftMirror.shared.flushAll()
    }

    /// Every gateway this phone knows, with the token-keyed folder names older builds used for it.
    private var knownGateways: [ComposerDisk.Gateway] {
        let disk = ComposerDisk.shared
        var out = accounts.servers.map { url in
            ComposerDisk.Gateway(key: disk.key(for: url), server: url,
                                 legacyKeys: accounts.credential(url).map { [API.accountID(for: $0)] } ?? [])
        }
        if let server = API.shared.baseURL, let legacy = API.shared.accountID {
            out.append(ComposerDisk.Gateway(key: disk.key(for: server), server: server, legacyKeys: [legacy]))
        }
        return out
    }

    /// Scan every draft folder on the phone and move each into the gateway it belongs to (see `ComposerDisk.adopt`).
    /// Open chats whose drafts gained something reload them from disk, so nothing typed is overwritten.
    func adoptDrafts() {
        guard !DemoMode.isOn else { return }
        let changed = ComposerDisk.shared.adopt(knownGateways, current: draftAccount)
        recoverableDrafts = ComposerDisk.shared.orphans
        guard !changed.isEmpty else { return }
        for chat in Array(chats.values) + Array(newChats.values) where changed.contains(chat.draftKey ?? "") {
            chat.reloadDraftFromDisk()
        }
    }

    /// Move drafts from an earlier sign-in into the gateway signed in now (Settings).
    func adoptRecoverableDrafts(_ id: String) {
        guard let target = draftAccount else { return }
        for chat in Array(chats.values) + Array(newChats.values) { chat.flushDraft() }
        do { try ComposerDisk.shared.merge(id, into: target) } catch { return }
        adoptDrafts()
        for chat in Array(chats.values) + Array(newChats.values) { chat.reloadDraftFromDisk() }
    }

    func deleteRecoverableDrafts(_ id: String) {
        ComposerDisk.shared.deleteAll(id)
        recoverableDrafts = ComposerDisk.shared.orphans
    }

    /// Settings: "Delete Drafts on This Phone" for the gateway signed in now. The Mac's backup copies stay until
    /// each chat's draft is sent or discarded there.
    func deleteDraftsOnThisPhone() {
        guard let account = draftAccount else { return }
        ComposerDisk.shared.deleteAll(account)
        for chat in Array(chats.values) + Array(newChats.values) { chat.discardDraftLocally() }
    }

    /// Ask the bridge for its id and whether it keeps draft backups. A folder from the same Mac under another
    /// address is adopted once the id is known.
    func learnBridge() async {
        let api = API.shared
        guard !DemoMode.isOn, let server = api.baseURL, let caps = try? await api.capabilities(), API.shared === api else { return }
        ReplyNotifier.shared.bridgeAnnounces = caps.announces
        #if canImport(UIKit)
        RelayRegistration.shared.configure(api.accountID, supported: caps.features.contains("push_relay_v1"))
        #endif
        DraftMirror.shared.setSupported(caps.drafts, server: server)
        if let id = caps.bridgeID, ComposerDisk.shared.noteBridge(id, for: ComposerDisk.shared.key(for: server)) { adoptDrafts() }
        DraftMirror.shared.flushAll()
    }

    /// Write every open chat's draft now (a long draft waits for a typing pause) and send backups to the Mac.
    /// Before the app leaves the foreground and before the signed-in gateway changes.
    func parkDrafts() {
        for chat in Array(chats.values) + Array(newChats.values) { chat.flushDraft() }
        DraftMirror.shared.flushAll()
    }

    var hasLiveRuns: Bool { chats.values.contains { $0.isRunning } || newChats.values.contains { $0.isRunning } }
    /// A queued or guide message that hasn't reached the Mac yet, in any open chat.
    var hasUnsentMessages: Bool {
        (Array(chats.values) + Array(newChats.values)).contains { $0.outgoing.contains { !$0.onMac && $0.problem == nil } }
    }

    func hasLiveRuns(excluding chat: ChatModel) -> Bool {
        chats.values.contains { $0 !== chat && $0.isRunning } || newChats.values.contains { $0 !== chat && $0.isRunning }
    }

    func resumeLiveRuns() {
        for c in chats.values { c.resumeIfNeeded() }
    }

    func connect(_ login: GatewayLogin) throws {
        guard !DemoMode.isOn else { throw APIError.notSignedIn }
        guard let origin = SavedGateways.origin(login.server) else { throw APIError.badResponse }
        let canonical = GatewayLogin(server: origin, token: login.token)
        guard accounts.remember(canonical) else {
            throw APIError.http(0, "Unable to save this device’s sign-in in Keychain.")
        }
        // Unconfirmed sends and caches stay with the exact grant. Unsent drafts belong to the gateway: a new
        // grant for the same address (re-pairing, signing in again) finds them.
        changeGateway(canonical)
    }

    @ObservationIgnored let sessionRecheck = SessionRecheck()

    /// A request answered 401. Re-checks once (see SessionRecheck) and forgets the saved login only if the Mac
    /// says 401 again for the same login. Safe to call from every failing request at once.
    func sessionExpired() {
        let client = API.shared
        guard client.isSignedIn else { return }
        Task {
            let expired = await sessionRecheck.confirmExpired { _ = try await client.health() }
            // The person may have switched gateways or signed out while the check ran.
            guard expired, API.shared === client else { return }
            forgetExpiredLogin()
        }
    }

    /// The person asked to sign in again: no re-check, the saved login goes now.
    func signInAgain() { forgetExpiredLogin() }

    private func forgetExpiredLogin() {
        guard let server = API.shared.baseURL else { return }
        #if canImport(UIKit)
        if let account = API.shared.accountID { RelayRegistration.shared.signOut(account) }
        #endif
        if accounts.credential(server)?.token == API.shared.token { _ = accounts.forget(server) }
        accounts.defaults.set(server.absoluteString, forKey: "server")
        // Keep device-protected writing in its original grant scope after involuntary sign-out.
        changeGateway(nil)
    }

    func savedServer(forAccount id: String) -> URL? {
        guard !DemoMode.isOn else { return nil }
        return savedGateways.first { accounts.credential($0).map(API.accountID(for:)) == id }
    }

    func switchGateway(_ url: URL) throws {
        guard !DemoMode.isOn, let login = accounts.credential(url) else { throw APIError.notSignedIn }
        accounts.defaults.set(login.server.absoluteString, forKey: "server")
        changeGateway(login)
    }

    func openDestinationChat(_ chat: SessionSummary, on login: GatewayLogin) throws {
        guard accounts.credential(login.server) == login else { throw APIError.notSignedIn }
        if API.shared.baseURL != login.server || API.shared.token != login.token { try switchGateway(login.server) }
        inboxPath = [ChatRef(profile: chat.profile, sessionId: chat.id)]
    }

    /// Remove the local entry before waiting for a best-effort revoke, so it cannot become
    /// the active destination during that request. Send the captured grant to its own host.
    func forgetGateway(_ url: URL) async {
        guard !DemoMode.isOn, let login = accounts.credential(url), login.server != API.shared.baseURL else { return }
        let account = API.accountID(for: login)
        #if canImport(UIKit)
        RelayRegistration.shared.signOut(account)
        #endif
        _ = accounts.forget(login.server)
        savedGateways = accounts.servers
        // Unsent drafts stay on this phone, keyed by the gateway, and come back on the next sign-in to it.
        DevicePreferences.forget(account)
        let client = API.shared
        async let revoke: Void? = try? client.revokeSavedDevice(login)
        await InboxDisk.shared.forget(account)
        _ = await revoke
    }

    /// Try the whole app on sample chats, with no Mac. Nothing is sent anywhere.
    func enterSample() {
        UserDefaults.standard.set(true, forKey: DemoMode.sampleKey)
        changeGateway(DemoMode.login)
    }

    /// Back to the sign-in screen (or the saved Mac, if one is signed in).
    func leaveSample() {
        UserDefaults.standard.set(false, forKey: DemoMode.sampleKey)
        changeGateway(accounts.restore())
        ReplyNotifier.shared.registerIfAuthorized()
    }

    func signOut() {
        if DemoMode.sample { return leaveSample() }
        #if canImport(UIKit)
        if let account = API.shared.accountID { RelayRegistration.shared.signOut(account) }
        #endif
        if let server = API.shared.baseURL { _ = accounts.forget(server) }
        // Unsent drafts are NOT deleted: they stay on this phone (and on the Mac's backup) keyed by the gateway,
        // and reappear on the next sign-in to it. Deleting them is a separate choice in Settings.
        if let account = inboxAccount {
            Task { await InboxDisk.shared.forget(account) }
            DevicePreferences.forget(account)
        }
        changeGateway(nil)
    }

    private func changeGateway(_ login: GatewayLogin?) {
        #if os(iOS) && canImport(FluidAudio)
        standby.gatewayWillChange(signingOut: login == nil)
        voiceCenter.gatewayWillChange()
        #endif
        ScrollDiagnostics.shared.reset()
        parkDrafts()
        inboxPath.removeAll()
        for chat in chats.values { chat.cancelLocalFollow() }
        inboxes.removeAll()
        API.activate(login)
        ContextStore.shared.reset()
        #if canImport(UIKit)
        RelayRegistration.shared.reset()
        #endif
        savedGateways = DemoMode.isOn ? [] : accounts.servers
        gatewaySession = UUID()
        loadError = nil
        status.reset()
        health = nil
        checkedConnection = false
        healthRequest = UUID()
        lastHealthCheck = nil
        healthFailure = nil
        needsLogin = false
        bots = []
        botsLoaded = false
        botRequest = UUID()
        signedIn = login != nil
        chats = [:]
        newChats.removeAll()
        recentChatKeys.removeAll()
        visibleChats.removeAllObjects()
        catalogStore.reset()
        // A new sign-in may be the same gateway as drafts saved under an older token: adopt them before any chat
        // opens, then retry saves that failed while signed out, and learn the bridge's id.
        ComposerDisk.shared.retryUnsaved()
        adoptDrafts()
        ReplyNotifier.shared.bridgeAnnounces = false  // until the new gateway's bridge says it announces
        if login != nil { Task { await learnBridge() } }
        publishShareDirectory()
    }

    // MARK: per-chat runtime choice (device-local mirror of the session lock in state.db)

    func savedChoice(profile: String, session: String) -> RuntimeChoice? {
        guard let key = inboxKey(profile: profile, filter: "runtime/" + session), let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(RuntimeChoice.self, from: data)
    }

    func saveChoice(_ choice: RuntimeChoice, profile: String, session: String) {
        guard let key = inboxKey(profile: profile, filter: "runtime/" + session) else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(choice), forKey: key)
    }
}
