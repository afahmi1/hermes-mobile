import Foundation
import CryptoKit

/// The grant fingerprint scopes both notification grouping and tap navigation across gateways.
struct ReplyDestination: Equatable {
    let account: String
    let profile: String
    let session: String

    init(account: String, profile: String, session: String) {
        self.account = account
        self.profile = profile
        self.session = session
    }

    /// The chat a notification opens, from its userInfo: local notifications and the bridge's pushes carry the
    /// same three keys. A push without them (the bridge's `--push-test`) opens no chat.
    init?(userInfo: [AnyHashable: Any]) {
        guard let account = userInfo["account"] as? String, let profile = userInfo["profile"] as? String,
              let session = userInfo["session"] as? String, !account.isEmpty, !profile.isEmpty, !session.isEmpty
        else { return nil }
        self.init(account: account, profile: profile, session: session)
    }

    var identifier: String { [account, profile, session].map { "\($0.utf8.count):\($0)" }.joined() }

    var collapseID: String { eventID(nil) }

    /// Match the bridge's per-event identifier. A replay is the same alert, but the next reply is not.
    func eventID(_ key: String?) -> String {
        let value = identifier + (key.map { "\0" + $0 } ?? "")
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32).description
    }

    func at(_ session: String) -> Self { Self(account: account, profile: profile, session: session) }

    var userInfo: [String: String] { ["account": account, "profile": profile, "session": session] }

    @MainActor func open(in app: AppModel) -> Bool {
        if app.inboxAccount != account {
            guard let server = app.savedServer(forAccount: account), (try? app.switchGateway(server)) != nil else { return false }
        }
        guard app.inboxAccount == account else { return false }
        app.inboxPath = [ChatRef(profile: profile, sessionId: session)]
        return true
    }
}

struct LocalPushEvent: Decodable {
    let kind: ReplyEvent
    let profile, session, chat, title, body, key: String
    let subtitle: String?
    let quiet: Bool?
}

struct PushPresenceReply: Decodable {
    let badge, localCursor: Int?
    let localEvents: [LocalPushEvent]?
    let pushEnabled, pushRegistered: Bool?
    let visibleRoot: String?
}

/// What happened in a chat that the person may want to hear about.
enum ReplyEvent: String, Decodable {
    case reply, approval, question, failure, task

    /// The notification's title. The bridge's pushes use the same words (bridge_push.COPY).
    func title(bot: String, worked: TimeInterval? = nil) -> String {
        switch self {
        case .reply:
            let took = worked.flatMap { $0 >= 60 ? " · \(Int($0 / 60)) min" : nil } ?? ""
            return bot + (took.isEmpty ? "" : " finished" + took)
        case .approval: return bot + " needs your approval"
        case .question: return bot + " has a question"
        case .failure: return bot + " could not finish"
        case .task: return bot + " finished a background task"
        }
    }

    /// The body when there is no one-line excerpt to show.
    var fallback: String {
        switch self {
        case .reply: "Your reply is ready."
        case .approval: "Open the chat to review the request."
        case .question: "Open the chat to answer."
        case .failure: "Open the chat for details."
        case .task: "A background task finished."
        }
    }

    /// A question or an approval leaves the run going; the others end it.
    var endsRun: Bool { self == .reply || self == .failure }
}

/// Whether a notification that arrives while the app is open is shown. The chat on screen already shows its own
/// reply; anything else (another chat, a "Try again when limits reset" send, a reply from another device's chat)
/// would otherwise vanish without a trace, because the app suppressed every banner in the foreground.
enum ForegroundPolicy {
    static func shows(_ notification: ReplyDestination?, visibleChat: ReplyDestination?, away: Bool = false,
                      root: String? = nil, visibleRoot: String? = nil, thread: String? = nil) -> Bool {
        guard !away, let notification, let visibleChat else { return true }
        return !matches(notification, chat: visibleChat, root: root, visibleRoot: visibleRoot, thread: thread)
    }

    static func matches(_ destination: ReplyDestination?, chat: ReplyDestination,
                        root: String? = nil, visibleRoot: String?, thread: String?) -> Bool {
        let shown = chat.at(visibleRoot ?? chat.session)
        return destination == chat || destination == shown || thread == shown.identifier || thread == chat.identifier
            || (root.map { destination?.at($0) == shown } ?? false)
    }

    enum Presentation { case hidden, quiet, alert }

    static func presentation(shows: Bool, passive: Bool) -> Presentation {
        guard shows else { return .hidden }
        return passive ? .quiet : .alert
    }
}

#if canImport(UIKit)
import UIKit
import UserNotifications
import Observation

/// Tells the person a reply landed, a run failed, or that Hermes is waiting on an approval or a question.
///
/// - APNs push, from the bridge, is the one source when the Mac can push and its bridge announces (`push_v2`):
///   it sees every turn to its end, wherever it started (this phone, the desktop app, T3, a cron job, a
///   background task), and pushes unless this phone is showing that very chat (see `PushRegistration` and
///   Bridge/bridge_push.py). The app then posts nothing of its own, so nothing doubles up.
/// - Local, from here, only when the Mac can't push (no APNs key) or runs an older bridge: the phone knows about
///   an event while it still follows the run, roughly thirty seconds after the app leaves the foreground.
/// Opening a chat clears its notifications and tells the bridge, which keeps the badge as the count of unread
/// chats on every device.
@MainActor @Observable
final class ReplyNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ReplyNotifier()
    var destination: ReplyDestination?
    /// Text typed into a notification's Reply action, consumed by the app when it opens that chat.
    var pendingReply: String?

    private var grace: UIBackgroundTaskIdentifier = .invalid
    private(set) var away = false
    /// Last run given a quiet heads-up in each active chat, scoped to its gateway and profile.
    private var warned: [String: Date] = [:]
    private var asked = false
    weak var appRef: AppModel?
    /// The chat on screen, scoped to its gateway. It shows its own replies; other chats still notify.
    private(set) var visibleChat: ReplyDestination?
    private var visibleRoot: String?
    private var visibleOwner: UUID?
    private var posted: [String] = []
    private var isAway: Bool { away || UIApplication.shared.applicationState != .active }
    /// The signed-in bridge announces every event itself (`BridgeCapabilities.announces`).
    var bridgeAnnounces = false

    func install() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // Long-press a notification to type a reply. It queues like any other send and goes when the Mac answers.
        center.setNotificationCategories([NotificationActions.replyCategory])
    }

    /// Ask at the first send, when the reason is obvious, and never again.
    func askOnce() {
        #if DEBUG && targetEnvironment(simulator)
        // A system prompt would leave the scratch playback probe's next launch inactive.
        if VoiceSimulatorProbe.utterance != nil || HMStandbyJoinedProbe.isOn || UserDefaults.standard.bool(forKey: "HMStandbyConversation") { return }
        #endif
        guard !DemoMode.isOn, !asked else { return }
        asked = true
        Task {
            let center = UNUserNotificationCenter.current()
            guard await center.notificationSettings().authorizationStatus == .notDetermined, !DemoMode.isOn else { return }
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
            if granted, !DemoMode.isOn { UIApplication.shared.registerForRemoteNotifications() }
        }
    }

    /// Already allowed on an earlier launch: ask APNs for this install's token again (it can change).
    func registerIfAuthorized() {
        guard !DemoMode.isOn else { return }
        Task {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            guard !DemoMode.isOn else { return }
            if status == .authorized || status == .provisional || status == .ephemeral {
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    func inactive() { away = true }

    func left(liveRuns: Bool) {
        away = true
        guard liveRuns, grace == .invalid else { return }
        grace = UIApplication.shared.beginBackgroundTask(withName: "Follow reply") { [weak self] in
            // iOS calls this on the main thread just before it suspends the app. The task must end here, and
            // from now on only the Mac can tell the person, so it hears about it first.
            MainActor.assumeIsolated { self?.stopFollowing(expiring: true) }
        }
    }

    func returned() {
        away = false
        endGrace()
        if let chat = visibleChat { clearDelivered(chat) }
    }

    /// Give the background time back as soon as nothing is running.
    func settled(liveRuns: Bool) {
        // Local polling also follows desktop and scheduled turns that have no ChatModel.
        if !liveRuns && !PushRegistration.shared.usesLocalFeed { stopFollowing() }
    }

    /// The app is about to stop following its runs: a queued follow-up or a run it didn't hear end is the
    /// bridge's to announce now, not in thirty-five seconds.
    private func stopFollowing(expiring: Bool = false) {
        guard grace != .invalid else { return }
        defer { endGrace() }
        guard away else { return }
        let push = PushRegistration.shared
        push.stoppedFollowing()
        // If the Mac cannot push, leave one silent heads-up for each run that is still going.
        guard expiring, !push.macCanPush, let app = appRef, let account = app.inboxAccount else { return }
        var active: [String: Date] = [:]
        for (_, chat) in app.openChats where chat.isRunning {
            guard let sid = chat.sessionId, let started = chat.runStarted else { continue }
            let key = ReplyDestination(account: account, profile: chat.profile, session: sid).identifier
            active[key] = started
            guard warned[key] != started else { continue }
            post(.reply, bot: app.botName(chat.profile), account: account, profile: chat.profile,
                 session: sid, detail: "Still working. Open the app to see the reply.", quiet: true)
        }
        warned = active
    }

    private func endGrace() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }

    typealias Event = ReplyEvent

    func post(_ event: Event, bot: String, account: String?, profile: String, session: String?,
              detail: String? = nil, worked: TimeInterval? = nil, quiet: Bool = false, key: String? = nil) {
        guard let account, let session else { return }
        let push = PushRegistration.shared
        if !quiet && ((bridgeAnnounces && push.macCanPush) || push.usesLocalFeed) { return }
        schedule(event, chat: ReplyDestination(account: account, profile: profile, session: session),
                 title: event.title(bot: bot, worked: worked), detail: detail, quiet: quiet, key: key)
    }

    func receive(_ event: LocalPushEvent, account: String) {
        let chat = ReplyDestination(account: account, profile: event.profile, session: event.session)
        let root = event.chat.split(separator: "/", maxSplits: 1).last.map(String.init)
        schedule(event.kind, chat: chat, title: event.subtitle ?? event.title,
                 detail: event.body, quiet: event.quiet == true, key: event.key, root: root)
    }

    private func schedule(_ event: Event, chat: ReplyDestination, title: String, detail: String?,
                          quiet: Bool = false, key: String?, root: String? = nil) {
        let id = chat.eventID(key ?? (quiet ? "still-working" : UUID().uuidString))
        guard !posted.contains(id) else { return }
        posted.append(id)
        if posted.count > 256 { posted.removeFirst() }
        guard ForegroundPolicy.shows(chat, visibleChat: visibleChat, away: isAway,
                                     root: root, visibleRoot: visibleRoot) else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        // One readable sentence of what happened. iOS hides the body on a locked phone unless the person
        // chose "Show Previews: Always", so excerpts follow their own privacy setting.
        content.body = detail.flatMap { $0.isEmpty ? nil : $0 } ?? event.fallback
        content.sound = quiet ? nil : .default
        if quiet { content.interruptionLevel = .passive }
        else if event == .approval || event == .question { content.interruptionLevel = .timeSensitive }
        content.threadIdentifier = chat.at(root ?? chat.session).identifier
        content.categoryIdentifier = "reply"
        content.userInfo = chat.userInfo

        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in self?.posted.removeAll { $0 == id } }
        }
    }

    /// A chat came on screen (nil: one without a session yet).
    func watch(_ chat: ReplyDestination?, owner: UUID) {
        visibleOwner = owner
        if visibleChat != chat { visibleRoot = nil }
        visibleChat = chat
        PushRegistration.shared.visible(chat)
        if let chat, !isAway {
            clearDelivered(chat)
            PushRegistration.shared.read(chat)
        }
    }

    func resolveVisible(_ chat: ReplyDestination, root: String?) {
        guard visibleChat == chat else { return }
        guard visibleRoot != root else { return }
        visibleRoot = root
        if root != nil && !isAway { clearDelivered(chat) }
    }

    /// Another view may already show the same chat, for example in a different tab.
    func unwatch(owner: UUID) {
        guard visibleOwner == owner else { return }
        visibleOwner = nil
        visibleChat = nil
        visibleRoot = nil
        PushRegistration.shared.visible(nil)
    }

    /// Opening a chat answers its notifications: take them out of Notification Center. Local ones use the
    /// collapse id; a push can arrive under another id (older bridges, simulated pushes), so match the chat too.
    private func clearDelivered(_ chat: ReplyDestination) {
        let root = visibleRoot
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [chat.collapseID])
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let ids = delivered.filter {
                let content = $0.request.content
                return ForegroundPolicy.matches(ReplyDestination(userInfo: content.userInfo), chat: chat,
                                                visibleRoot: root, thread: content.threadIdentifier)
            }
                .map(\.request.identifier)
            if !ids.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let chat = ReplyDestination(userInfo: response.notification.request.content.userInfo) else { return }
        let text = response.actionIdentifier == "reply" ? (response as? UNTextInputNotificationResponse)?.userText : nil
        let reply = text.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        await MainActor.run {
            self.pendingReply = reply
            self.destination = chat
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let content = notification.request.content
        let chat = ReplyDestination(userInfo: content.userInfo)
        let thread = content.threadIdentifier
        let show = await MainActor.run {
            ForegroundPolicy.shows(chat, visibleChat: self.visibleChat, away: self.isAway,
                                   visibleRoot: self.visibleRoot, thread: thread)
        }
        switch ForegroundPolicy.presentation(shows: show, passive: content.interruptionLevel == .passive) {
        case .hidden: return []
        case .quiet: return [.list, .badge]
        case .alert: return [.banner, .list, .sound, .badge]
        }
    }
}
#else
import Foundation

/// The model sources also compile into macOS test executables, where there is nothing to notify.
@MainActor
final class ReplyNotifier {
    static let shared = ReplyNotifier()
    typealias Event = ReplyEvent
    var away = false
    var bridgeAnnounces = false
    private(set) var visibleChat: ReplyDestination?
    func install() {}
    func askOnce() {}
    func registerIfAuthorized() {}
    func inactive() { away = true }
    func left(liveRuns: Bool) { away = true }
    func returned() { away = false }
    func settled(liveRuns: Bool) {}
    func post(_ event: Event, bot: String, account: String?, profile: String, session: String?,
              detail: String? = nil, worked: TimeInterval? = nil, quiet: Bool = false, key: String? = nil) {}
    private var visibleOwner: UUID?
    func watch(_ chat: ReplyDestination?, owner: UUID) { visibleOwner = owner; visibleChat = chat }
    func unwatch(owner: UUID) { if visibleOwner == owner { visibleChat = nil; visibleOwner = nil } }
}
#endif

/// Hermes's "say nothing" tokens (`[SILENT]`, `NO_REPLY`): a turn with no news for the person ends on one. Hermes's
/// own gateways drop such replies; nothing here should announce them either. Only a reply that is exactly one of the
/// unmistakable tokens counts: this is a chat someone is talking in, and "Silent." or "No reply." is an answer.
/// Mirrors the strict rule in Bridge/bridge_silence.py (Tests/test_silence.py holds the same cases).
enum Silence {
    static let tokens: Set<String> = ["[SILENT]", "NO_REPLY", "[静默]", "[沉默]"]

    private static func canonical(_ text: String) -> String {
        var t = String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.properties.generalCategory != .format }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("```"), t.hasSuffix("```"), t.count >= 6 {
            var inner = String(t.dropFirst(3).dropLast(3))
            if let newline = inner.firstIndex(of: "\n") { inner = String(inner[inner.index(after: newline)...]) }
            t = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while t.count >= 2, t.hasPrefix("`"), t.hasSuffix("`") {
            t = t.trimmingCharacters(in: CharacterSet(charactersIn: "`")).trimmingCharacters(in: .whitespaces)
        }
        t = t.uppercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: "[ ", with: "[").replacingOccurrences(of: " ]", with: "]")
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "*_~.,;:!?。！？、 "))
    }

    /// True when a whole reply is a "nothing to tell the person" token.
    static func isSilent(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count <= 40 && tokens.contains(canonical(trimmed))
    }

    static func visibleReply(_ text: String) -> String {
        if isSilent(text) { return "" }
        var lines = text[...]
        while let boundary = lines.lastIndex(where: { $0.isNewline }) {
            let last = lines[lines.index(after: boundary)...]
            let prefix = lines[..<boundary]
            if isSilent(String(last)) {
                guard let end = prefix.lastIndex(where: { !$0.isWhitespace }) else { return "" }
                return String(prefix[...end])
            }
            guard last.unicodeScalars.allSatisfy({ $0.properties.isWhitespace || $0.properties.generalCategory == .format }) else { break }
            lines = prefix
        }
        return text
    }
}

/// The first sentence of a reply as plain text, for a notification or widget line.
enum Headline {
    static func of(_ markdown: String, limit: Int = 160) -> String? {
        var text = MarkdownBlock.plainText(markdown)
        // Skip code and list noise: take the first line with real words.
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        text = lines.first { $0.count > 3 && !$0.hasPrefix("```") && !$0.hasPrefix("|") } ?? ""
        guard !text.isEmpty else { return nil }
        if let end = text.range(of: #"[.!?](\s|$)"#, options: .regularExpression) { text = String(text[..<end.upperBound]) }
        text = text.trimmingCharacters(in: .whitespaces)
        return text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }
}
