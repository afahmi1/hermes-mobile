import ActivityKit
import Foundation
import Observation
import OSLog
import UIKit
import WidgetKit

/// Drives the system surfaces from the app's own state: one Live Activity per chat whose turn is running, and the
/// widget snapshot in the App Group folder. It only reads `ChatModel` and `AppModel`; sending and approving still go
/// through the chat's own paths.
///
/// A Live Activity starts when a turn starts while the app is open (iOS only allows that in the foreground), follows
/// it while the app runs (including the background time the app asks for), and ends with the outcome. If iOS
/// suspends the app mid-turn, a bridge that supports Live Activity pushes keeps it current; otherwise it is marked
/// stale after `staleAfter` and the reply notification still arrives.
@MainActor
final class AgentActivityCenter {
    static let shared = AgentActivityCenter()

    typealias LiveActivity = Activity<AgentActivityAttributes>
    private static let log = Logger(subsystem: "wtf.zayd.hermesmobile", category: "LiveActivity")

    /// Steps the Lock Screen shows at most this often, so a burst of tool events doesn't spend the update budget.
    static let minimumInterval: TimeInterval = 1.5
    /// Without a word from the app or the bridge for this long, the activity reads as out of date.
    static let staleAfter: TimeInterval = 10 * 60

    private struct Watch {
        weak var chat: ChatModel?
        var activity: LiveActivity?
        var startedAt = Date()
        var completedBase = 0
        var failedBase = 0
        var last: AgentActivityAttributes.ContentState?
        var lastPushed = Date.distantPast
        var flush: Task<Void, Never>?
        var tokenTask: Task<Void, Never>?
        /// The activity's APNs token and the session it was registered under (nil for a chat not yet on the Mac).
        var token: String?
        var tokenSession: String?
    }

    private weak var app: AppModel?
    private var watches: [ObjectIdentifier: Watch] = [:]
    private var installed = false

    // MARK: Setup

    /// Called once the app model exists. Ends activities left by an earlier launch (their chats are gone from
    /// memory, so nothing would ever update them) and starts publishing the widget snapshot.
    func install(app: AppModel) {
        self.app = app
        guard !installed else { return }
        installed = true
        AppModel.chatOpened = { [weak self] chat in self?.watch(chat) }
        for (_, chat) in app.openChats { watch(chat) }  // opened before this ran (a launch link)
        for activity in LiveActivity.activities where !isWatched(activity) {
            let content = activity.content.state
            Task { await activity.end(ActivityContent(state: Self.orphaned(content), staleDate: nil), dismissalPolicy: .immediate) }
        }
        observeApp()
        app.publishWidgetSnapshot()
        Task { await AgentActivityPush.shared.learn() }
    }

    /// The intent handlers must exist before any scene does: iOS can launch the app in the background just to run
    /// a Lock Screen approval.
    static func installIntentHandlers() {
        AgentIntentHandlers.answerApproval = { answer in try await AgentActivityCenter.shared.answer(answer) }
    }

    private func isWatched(_ activity: LiveActivity) -> Bool {
        watches.values.contains { $0.activity?.id == activity.id }
    }

    /// A chat the app has in memory. Observed for its whole life in memory; cheap to call repeatedly.
    func watch(_ chat: ChatModel) {
        let key = ObjectIdentifier(chat)
        guard watches[key] == nil else { return }
        watches[key] = Watch(chat: chat)
        observe(chat)
        if chat.isRunning { changed(chat) }
    }

    private func observe(_ chat: ChatModel) {
        withObservationTracking {
            _ = chat.isRunning
            _ = chat.status
            _ = chat.approval
            _ = chat.questions.count
            _ = chat.completedTick
            _ = chat.failedTick
            _ = chat.activityTick
            _ = chat.title
            _ = chat.sessionId
        } onChange: { [weak self, weak chat] in
            Task { @MainActor in
                guard let self, let chat, self.watches[ObjectIdentifier(chat)] != nil else { return }
                self.changed(chat)
                self.observe(chat)
            }
        }
    }

    /// Health, sign-in, the chat on screen and the app's own lifecycle all change what the widget says.
    private func observeApp() {
        guard let app else { return }
        withObservationTracking {
            _ = app.signedIn
            _ = app.checkedConnection
            _ = app.needsLogin
            _ = app.healthFailure
            _ = app.health?.ok
            _ = app.health?.phase
            _ = app.health?.gatewayState
            _ = app.bots.count
            _ = app.gatewaySession
            _ = ReplyNotifier.shared.visibleChat
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, let app = self.app else { return }
                app.publishWidgetSnapshot()
                self.dismissFinishedOnScreen()
                self.observeApp()
                await AgentActivityPush.shared.learn()
            }
        }
    }

    /// The app came to the foreground.
    func becameActive() {
        dismissFinishedOnScreen()
        for (_, watch) in watches {
            if let chat = watch.chat, chat.isRunning { changed(chat) }
        }
    }

    // MARK: Following a turn

    private func changed(_ chat: ChatModel) {
        let key = ObjectIdentifier(chat)
        guard var watch = watches[key] else { return }
        defer { watches[key] = watch }
        if chat.isRunning && watch.activity == nil {
            watch.startedAt = chat.runStarted ?? Date()
            watch.completedBase = chat.completedTick
            watch.failedBase = chat.failedTick
            watch.last = nil
            watch.token = nil
            watch.tokenSession = nil
            watch.activity = start(chat, watch: watch)
            if let activity = watch.activity { watch.tokenTask = followToken(activity, chat: chat) }
            app?.publishWidgetSnapshot()
            return
        }
        guard let activity = watch.activity else { return }
        // A new chat gets its session id after the first send: tell the bridge which chat the activity follows.
        if let token = watch.token, let sid = chat.sessionId, sid != watch.tokenSession {
            watch.tokenSession = sid
            let attributes = activity.attributes
            Task {
                await AgentActivityPush.shared.register(token: token, activity: activity.id, account: attributes.account,
                                                         profile: attributes.profile, session: sid)
            }
        }
        let state = AgentActivityMapper.state(snapshot(chat, watch: watch), startedAt: watch.startedAt)
        guard state != watch.last else { return }
        let phaseChanged = state.phase != watch.last?.phase
        watch.last = state
        if state.phase.isFinal {
            watch.flush?.cancel()
            watch.tokenTask?.cancel()
            watch.activity = nil
            let onScreen = isOnScreen(chat)
            Task {
                await activity.end(ActivityContent(state: state, staleDate: nil),
                                   dismissalPolicy: onScreen ? .immediate : .default)
            }
            app?.publishWidgetSnapshot()
            return
        }
        if phaseChanged { app?.publishWidgetSnapshot() }
        // Phase changes (an approval arrived) show at once; steps are coalesced.
        let wait = phaseChanged ? 0 : max(0, Self.minimumInterval - Date().timeIntervalSince(watch.lastPushed))
        watch.flush?.cancel()
        watch.flush = Task { [weak self] in
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled, let self else { return }
            self.push(state, to: activity, chat: chat, alert: phaseChanged && state.phase.needsYou)
        }
    }

    private func push(_ state: AgentActivityAttributes.ContentState, to activity: LiveActivity, chat: ChatModel, alert: Bool) {
        let key = ObjectIdentifier(chat)
        watches[key]?.lastPushed = Date()
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(Self.staleAfter),
                                      relevanceScore: AgentActivityRank.of(state.phase))
        // The approval itself already alerts as a time-sensitive notification. The Live Activity only lights up.
        let alertConfiguration = alert && UIApplication.shared.applicationState != .active
            ? AlertConfiguration(title: "\(state.title)", body: "\(state.step.title)", sound: .default) : nil
        Task { await activity.update(content, alertConfiguration: alertConfiguration) }
    }

    private func start(_ chat: ChatModel, watch: Watch) -> LiveActivity? {
        guard let app, let account = app.inboxAccount else { return nil }
        guard ActivityAuthorizationInfo().areActivitiesEnabled, UIApplication.shared.applicationState != .background else {
            Self.log.info("Live Activity not started: disabled or app in background")
            return nil
        }
        let attributes = AgentActivityAttributes(profile: chat.profile, botName: app.botName(chat.profile), account: account,
                                                 accent: HMTheme.thermoclineAccent.rawValue, sample: DemoMode.isOn)
        let state = AgentActivityMapper.state(snapshot(chat, watch: watch), startedAt: watch.startedAt)
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(Self.staleAfter),
                                      relevanceScore: AgentActivityRank.of(state.phase))
        // Sample Mode never asks for a push token: nothing about the sample leaves the phone.
        let push: PushType? = DemoMode.isOn || !AgentActivityPush.shared.supported(account: account) ? nil : .token
        do {
            let activity = try LiveActivity.request(attributes: attributes, content: content, pushType: push)
            watches[ObjectIdentifier(chat)]?.last = state
            Self.log.info("Live Activity started for a turn (push updates: \(push != nil, privacy: .public))")
            return activity
        } catch {
            Self.log.error("Live Activity request failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Sends the activity's APNs token to the bridge whenever iOS issues one, so the Mac can update it while the app
    /// is suspended.
    private func followToken(_ activity: LiveActivity, chat: ChatModel) -> Task<Void, Never>? {
        guard !activity.attributes.sample else { return nil }
        let account = activity.attributes.account
        let profile = activity.attributes.profile
        return Task { [weak self, weak chat] in
            for await data in activity.pushTokenUpdates {
                let token = data.map { String(format: "%02x", $0) }.joined()
                guard let chat else { return }
                let key = ObjectIdentifier(chat)
                self?.watches[key]?.token = token
                self?.watches[key]?.tokenSession = chat.sessionId
                await AgentActivityPush.shared.register(token: token, activity: activity.id, account: account,
                                                         profile: profile, session: chat.sessionId)
            }
        }
    }

    private func snapshot(_ chat: ChatModel, watch: Watch) -> TurnSnapshot {
        let running = chat.displayedItems.last { $0.kind == .tools }?.activities.last { $0.state == "running" }
        let approval = chat.approval.map {
            TurnSnapshot.PendingApproval(requestId: $0.requestId ?? $0.id, runId: $0.runId, generation: $0.generation,
                                         description: $0.description, command: $0.command, choices: $0.choices)
        }
        return TurnSnapshot(
            running: chat.isRunning, status: chat.status,
            tool: running.map { TurnSnapshot.Tool(name: $0.name, preview: $0.preview) },
            approval: approval, questionPending: chat.question != nil,
            completed: chat.completedTick > watch.completedBase, failed: chat.failedTick > watch.failedBase,
            error: chat.error, title: title(for: chat), session: chat.sessionId)
    }

    private func title(for chat: ChatModel) -> String? { app.flatMap { chat.surfaceTitle(app: $0) } }

    private func isOnScreen(_ chat: ChatModel) -> Bool {
        guard UIApplication.shared.applicationState == .active, let here = chat.notificationDestination else { return false }
        return ReplyNotifier.shared.visibleChat == here
    }

    /// A finished turn's activity stays on the Lock Screen until the person reads the chat.
    private func dismissFinishedOnScreen() {
        guard UIApplication.shared.applicationState == .active, let here = ReplyNotifier.shared.visibleChat else { return }
        for activity in LiveActivity.activities where activity.activityState == .ended || activity.activityState == .stale {
            let attributes = activity.attributes
            guard attributes.account == here.account, attributes.profile == here.profile,
                  activity.content.state.session == here.session, activity.content.state.phase.isFinal else { continue }
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// An activity whose chat is no longer followed by this launch.
    private static func orphaned(_ state: AgentActivityAttributes.ContentState) -> AgentActivityAttributes.ContentState {
        var state = state
        if !state.phase.isFinal {
            state.phase = .stopped
            state.step = .init(kind: .stopped, title: "Open the chat to check", detail: nil)
            state.endedAt = Date()
            state.approval = nil
        }
        return state
    }

    // MARK: Lock Screen approvals

    /// Runs `AnswerApprovalIntent` after iOS has authenticated the person. Answers through the open chat when it has
    /// this exact request, so its screen updates; otherwise straight to the bridge of the same gateway.
    func answer(_ answer: AgentIntentHandlers.ApprovalAnswer) async throws {
        guard API.shared.accountID == answer.account else { throw AgentIntentError.otherGateway }
        let choice = answer.approve ? "once" : "deny"
        for (_, watch) in watches {
            guard let chat = watch.chat, chat.profile == answer.profile, let request = chat.approval,
                  request.runId == answer.runId, (request.requestId ?? request.id) == answer.requestId else { continue }
            await chat.answer(request, choice: choice)
            return
        }
        try await API.shared.approve(profile: answer.profile, run: answer.runId, choice: choice,
                                     requestId: answer.requestId, generation: answer.generation)
        // No chat in memory to report back: show the answer on the activity until the bridge's next update.
        for activity in LiveActivity.activities where activity.content.state.approval?.requestId == answer.requestId {
            var state = activity.content.state
            state.phase = .working
            state.approval = nil
            state.step = .init(kind: .thinking, title: answer.approve ? "Approved" : "Denied", detail: nil)
            await activity.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(Self.staleAfter),
                                                  relevanceScore: AgentActivityRank.of(state.phase)))
        }
    }
}

// MARK: - The wake phrase

/// ActivityKit for `StandbyIslandRunner`, which decides what is shown and when. An actor, so that no call to iOS holds up the main
/// thread. A turn's activities are of another type, so nothing here can end one.
actor StandbyActivityCards: StandbyCards {
    @MainActor static let runner = StandbyIslandRunner(StandbyActivityCards(), allowance: .app(), island: StandbyIsland(lasts: lasts))

    /// `-HMStandbyCardLasts <s>` in a Debug build: iOS's eight hours pass sooner, to see what comes then.
    private static var lasts: Double {
        #if DEBUG
        let seconds = UserDefaults.standard.double(forKey: "HMStandbyCardLasts")
        if seconds > 0 { return seconds }
        #endif
        return StandbyIsland.eightHours
    }

    private typealias LiveActivity = Activity<StandbyActivityAttributes>
    private static let log = Logger(subsystem: "wtf.zayd.hermesmobile", category: "LiveActivity")
    private var activity: LiveActivity?
    private var following: Task<Void, Never>?

    func clear() async {
        forget()
        for card in LiveActivity.activities { await card.end(nil, dismissalPolicy: .immediate) }
    }

    func show(_ card: StandbyIsland.Card, gone: @escaping @MainActor @Sendable (StandbyIsland.End) -> Void) async -> Bool {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return false }
        do {
            // No push token: only the running app knows whether it listens.
            let new = try LiveActivity.request(attributes: StandbyActivityAttributes(accent: HMTheme.thermoclineAccent.rawValue),
                                               content: Self.content(card), pushType: nil)
            activity = new
            following = Task {
                for await state in new.activityStateUpdates {
                    if let end = Self.end(state) { return await gone(end) }
                }
            }
            return true
        } catch {
            Self.log.error("Wake phrase Live Activity request failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func change(_ card: StandbyIsland.Card) async { await activity?.update(Self.content(card)) }

    func close(_ card: StandbyIsland.Card) async {
        let last = activity
        forget()
        await last?.end(Self.content(card), dismissalPolicy: .default)
    }

    func check() async -> StandbyIsland.End? {
        guard let activity else { return nil }
        return Self.end(LiveActivity.activities.first { $0.id == activity.id }?.activityState ?? .dismissed)
    }

    private func forget() {
        following?.cancel()
        (activity, following) = (nil, nil)
    }

    private static func content(_ card: StandbyIsland.Card) -> ActivityContent<StandbyIsland.Card> {
        ActivityContent(state: card, staleDate: card.until, relevanceScore: AgentActivityRank.standby)
    }

    /// One that he swiped away and one that went because he turned Live Activities off look the same.
    private static func end(_ state: ActivityState) -> StandbyIsland.End? {
        switch state {
        case .dismissed: return ActivityAuthorizationInfo().areActivitiesEnabled ? .swiped : .ended
        case .ended: return .ended
        default: return nil
        }
    }
}

// MARK: - Widget snapshot

extension AppModel {
    /// Writes what the widget shows into the App Group folder and reloads the widget when anything visible changed.
    /// Local only: the folder is this phone's. In Sample Mode the snapshot is marked `sample`.
    func publishWidgetSnapshot() {
        guard let store = AgentSurfaceGroup.store else { return }
        let snapshot = widgetSnapshot(previous: WidgetSnapshotCache.last ?? store.read())
        guard snapshot.meaningful != WidgetSnapshotCache.last?.meaningful else { return }
        WidgetSnapshotCache.last = snapshot
        Task.detached(priority: .utility) {
            try? store.write(snapshot)
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotCache.kind)
        }
    }

    func widgetSnapshot(previous: WidgetSnapshot?, now: Date = Date()) -> WidgetSnapshot {
        guard signedIn, let account = inboxAccount, let server = API.shared.baseURL else { return .signedOut(now: now) }
        let name = DemoMode.isOn ? "Sample" : SavedGateways.displayName(server)
        let gateway = WidgetSnapshot.Gateway.reading(
            signedIn: true, checked: checkedConnection, needsLogin: needsLogin, failed: healthFailure != nil,
            phase: health?.phase, ok: health?.ok, gatewayState: health?.gatewayState,
            diagnosticHealth: status.payload?["gateway"]["health"].string)

        // Live state of chats in memory, by "profile/session".
        var live: [String: WidgetSnapshot.Chat.State] = [:]
        var liveChats: [WidgetSnapshot.Chat] = []
        for (_, chat) in openChats {
            guard let sid = chat.sessionId else { continue }
            let state: WidgetSnapshot.Chat.State = chat.approval != nil ? .approval
                : chat.question != nil ? .question : chat.isRunning ? .working : .idle
            live[chat.profile + "/" + sid] = state
            if state != .idle {
                liveChats.append(.init(profile: chat.profile, session: sid, title: AgentActivityMapper.chatTitle(chat.surfaceTitle(app: self)),
                                       bot: botName(chat.profile), lastActive: now, state: state))
            }
        }

        let prefix = account + "|"
        var seen = Set<String>()
        var chats: [WidgetSnapshot.Chat] = []
        let sessions = inboxes.filter { $0.key.hasPrefix(prefix) }.flatMap(\.value.sessions)
            .sorted { ($0.lastActive ?? $0.startedAt ?? 0) > ($1.lastActive ?? $1.startedAt ?? 0) }
        for s in sessions where s.archived != true && seen.insert(s.profile + "/" + s.id).inserted {
            let title = (s.title?.isEmpty == false ? s.title : nil) ?? s.preview
            chats.append(.init(profile: s.profile, session: s.id, title: AgentActivityMapper.chatTitle(title),
                               bot: botName(s.profile), lastActive: (s.lastActive ?? s.startedAt).map(Date.init(timeIntervalSince1970:)),
                               state: live[s.profile + "/" + s.id] ?? .idle))
        }
        for chat in liveChats where seen.insert(chat.id).inserted { chats.insert(chat, at: 0) }
        // The inbox not loaded yet this launch: keep the chats the widget already shows for this gateway.
        if chats.isEmpty, let previous, previous.gatewayName == name, previous.sample == DemoMode.isOn {
            chats = previous.chats.map { var c = $0; c.state = live[c.id] ?? .idle; return c }
        }
        chats.sort { a, b in
            let rank: (WidgetSnapshot.Chat.State) -> Int = { [.approval: 0, .question: 0, .working: 1, .idle: 2][$0] ?? 2 }
            if rank(a.state) != rank(b.state) { return rank(a.state) < rank(b.state) }
            return (a.lastActive ?? .distantPast) > (b.lastActive ?? .distantPast)
        }
        let first = bots.first
        return WidgetSnapshot(gateway: gateway, gatewayName: name, checkedAt: lastHealthCheck, sample: DemoMode.isOn,
                              accent: HMTheme.thermoclineAccent.rawValue, defaultBot: first?.id, defaultBotName: first?.name,
                              chats: Array(chats.prefix(WidgetSnapshot.maxChats)), savedAt: now)
    }
}

extension ChatModel {
    /// The chat's title, else the inbox's, else its first message (what the inbox shows for an untitled chat).
    func surfaceTitle(app: AppModel) -> String? {
        if let title, !title.isEmpty { return title }
        if let sid = sessionId,
           let summary = app.inboxes.values.lazy.flatMap(\.sessions).first(where: { $0.id == sid && $0.profile == profile }),
           let title = summary.title ?? summary.preview, !title.isEmpty { return title }
        return items.first { $0.kind == .user && !$0.text.isEmpty }?.text
    }
}

@MainActor
enum WidgetSnapshotCache {
    static let kind = "PrometheusStatus"
    static var last: WidgetSnapshot?
}

// MARK: - Live Activity pushes from the bridge

/// Tells the bridge each Live Activity's APNs token, so the Mac can keep the activity current while iOS has the app
/// suspended. Only bridges that list `live_activity_v1` are asked, and only for real gateways (never Sample Mode).
/// The bridge sends Live Activity pushes with its own APNs key; the push relay does not carry them.
@MainActor
final class AgentActivityPush {
    static let shared = AgentActivityPush()
    static let feature = "live_activity_v1"

    private var supportedAccounts: Set<String> = []
    private var checked: Set<String> = []

    func supported(account: String) -> Bool { supportedAccounts.contains(account) }

    /// Reads the signed-in bridge's features once per sign-in.
    func learn() async {
        let api = API.shared
        guard !DemoMode.isOn, let account = api.accountID, !checked.contains(account) else { return }
        guard let caps = try? await api.capabilities(), API.shared === api else { return }
        checked.insert(account)
        if caps.features.contains(Self.feature) { supportedAccounts.insert(account) } else { supportedAccounts.remove(account) }
    }

    func register(token: String, activity: String, account: String, profile: String, session: String?) async {
        let api = API.shared
        guard !DemoMode.isOn, api.accountID == account, supported(account: account) else { return }
        try? await api.registerActivityPush(token: token, activity: activity, environment: PushRegistration.environment,
                                            topic: PushRegistration.topic, profile: profile, session: session)
    }
}
