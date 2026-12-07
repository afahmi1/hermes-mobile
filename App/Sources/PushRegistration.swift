import UIKit
import UserNotifications

/// Keeps the Mac bridge informed of this install's APNs token, whether the app is on screen and which chat it
/// shows, and keeps the app icon's badge in step with the bridge's count of unread chats.
///
/// The bridge pushes a reply, failure, approval, question or finished background task unless this phone is
/// showing that very chat. "On screen" is a lease, not a flag: the app repeats it every `heartbeat` seconds and
/// the bridge forgets it soon after the repeats stop, so a phone that was suspended, killed or lost its network
/// can never hold notifications back. Leaving (background or inactive) is reported at once. Everything here is
/// best effort: a report that didn't arrive is sent again at the next change or heartbeat.
@MainActor
final class PushRegistration {
    static let shared = PushRegistration()

    /// Debug builds are signed with the development push entitlement, everything else with production. (The bridge
    /// also tries the other environment once if APNs calls the token bad, so a mismatched signing still works.)
    static var environment: String {
        #if DEBUG
        "sandbox"
        #else
        "production"
        #endif
    }

    /// The APNs topic is this app's bundle ID. Sending it means the bridge never has to be told which build
    /// (TestFlight, a local build under another team) is on the phone.
    static var topic: String? { Bundle.main.bundleIdentifier }

    struct Presence: Equatable {
        var away: Bool
        /// Older bridges wait out a grace window for an app that is away but still following its runs.
        var following: Bool
        /// The chat on screen (profile, session), when one is.
        var profile: String? = nil
        var session: String? = nil
        static let initial = Presence(away: true, following: false)
    }

    /// Seconds between "still on screen" reports. Bridge_push.FOREGROUND_TTL (10) forgets a report after it,
    /// so one lost heartbeat never lets a push through to the chat being read.
    static let heartbeat: Duration = .seconds(4)
    private var beating: Task<Void, Never>?

    private var token: String?
    private var sent: (key: String, enabled: Bool)? // "account|token" last accepted by the bridge
    private var sending = false
    private var resync = false
    private var wanted = Presence.initial
    private var feedAccount: String?
    private var feedEnabled = false
    private var backgroundPolling = false
    var usesLocalFeed: Bool { feedAccount == API.shared.accountID && feedEnabled }
    /// What the bridge last confirmed, per grant. Nil after a launch: the bridge may still hold an "away" from a run
    /// before the app was killed, so the first report always goes out.
    private var confirmed: (account: String, presence: Presence)?
    private var reporting = false

    /// A reply on another gateway can't suppress the current gateway's local fallback.
    var macCanPush: Bool {
        guard let token, let account = API.shared.accountID, let sent, sent.key == account + "|" + token else { return false }
        return sent.enabled
    }

    func received(_ deviceToken: Data) {
        let value = deviceToken.map { String(format: "%02x", $0) }.joined()
        if token != value { sent = nil }
        token = value
        sync()
    }

    /// Registers the token with the gateway that is signed in now. Repeats are free: only a new token or a
    /// different gateway sends a request, and never two at once. Also brings a new grant up to date on presence.
    func sync(force: Bool = false) {
        defer { report() }
        guard !DemoMode.isOn, let token, let account = API.shared.accountID else { return }
        let key = account + "|" + token
        if sending { resync = resync || force; return }
        guard force || sent?.key != key else { return }
        sending = true
        let api = API.shared
        Task {
            defer {
                sending = false
                let force = resync
                resync = false
                if force || API.shared !== api || self.token != token { sync(force: force) }
            }
            let registration = RelayRegistration.shared
            guard await registration.checkSupport(for: api, fetch: api.capabilities) else { return }
            let relay = await registration.registration(account: account, token: token, environment: Self.environment)
            guard !DemoMode.isOn, API.shared === api, self.token == token else { return }
            if relay == nil, registration.needsRegistration(account) {
                sent = nil
                return
            }
            let enabled = try? await api.registerPush(token: token, environment: Self.environment, topic: Self.topic,
                                                      account: account, relay: relay)
            guard API.shared === api, self.token == token, let enabled else { return }
            sent = enabled || !registration.needsRegistration(account) ? (key, enabled) : nil
        }
    }

    /// The app left the foreground (`following`: it holds background time for live runs) or came back.
    func presence(away: Bool, following: Bool = true) {
        let chat = ReplyNotifier.shared.visibleChat.flatMap { $0.account == API.shared.accountID ? $0 : nil }
        wanted = away ? Presence(away: true, following: following)
            : Presence(away: false, following: true, profile: chat?.profile, session: chat?.session)
        backgroundPolling = away && following && usesLocalFeed
        if !away || backgroundPolling { startBeating() } else { stopBeating() }
        report()
    }

    /// The chat on screen changed (nil: none). Only matters while the app is on screen.
    func visible(_ chat: ReplyDestination?) {
        guard !wanted.away else { return }
        let account = API.shared.accountID
        let shown = chat.flatMap { $0.account == account ? $0 : nil }
        wanted.profile = shown?.profile
        wanted.session = shown?.session
        report()
    }

    /// A chat was opened: it is read on every device, and the badge follows.
    /// Does not wait on `macCanPush`: on a cold launch from a notification tap, APNs registration may still be
    /// in flight when the chat appears. Pre-v2 bridges simply return 404 and the try? ignores it.
    func read(_ chat: ReplyDestination) {
        guard !DemoMode.isOn, chat.account == API.shared.accountID else { return }
        let api = API.shared
        Task {
            if let badge = try? await api.pushRead(profile: chat.profile, session: chat.session), API.shared === api {
                Self.setBadge(badge)
            }
        }
    }

    static func setBadge(_ count: Int) {
        UNUserNotificationCenter.current().setBadgeCount(max(0, count)) { _ in }
    }

    private func startBeating() {
        guard beating == nil else { return }
        beating = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.heartbeat)
                guard !Task.isCancelled, let self else { return }
                self.confirmed = nil  // the same report again: it renews the bridge's lease
                if !self.wanted.away { self.sync() } else { self.report() }
            }
        }
    }

    private func stopBeating() {
        beating?.cancel()
        beating = nil
    }

    /// The app's background time is ending (iOS is about to suspend it, or its last run settled): from now on
    /// the bridge announces what happens, without waiting out its grace window.
    func stoppedFollowing() {
        guard wanted.away else { return }
        presence(away: true, following: false)
    }

    /// One report at a time, in order, until the bridge has the latest. A failed one is retried at the next change.
    private func report() {
        guard !DemoMode.isOn, !reporting, let account = API.shared.accountID else { return }
        let target = wanted
        if let confirmed, confirmed.account == account, confirmed.presence == target { return }
        reporting = true
        let api = API.shared
        let cursorKey = "hm.push.cursor." + account
        let after = UserDefaults.standard.object(forKey: cursorKey) as? Int ?? -1
        let time = BackgroundTime("Push presence")  // the request has to leave before iOS suspends the app
        let visible = target.profile.flatMap { p in target.session.map { (profile: p, session: $0) } }
        Task {
            var ok = false
            do {
                let reply = try await api.pushPresence(away: target.away, following: target.following,
                                                       visible: visible, after: after)
                ok = true
                if API.shared === api {
                    feedAccount = account
                    feedEnabled = reply.localCursor != nil && reply.pushEnabled == false
                    if let badge = reply.badge { Self.setBadge(badge) }
                    if let visible, wanted == target {
                        ReplyNotifier.shared.resolveVisible(ReplyDestination(account: account, profile: visible.profile,
                                                                             session: visible.session), root: reply.visibleRoot)
                    }
                    for event in reply.localEvents ?? [] { ReplyNotifier.shared.receive(event, account: account) }
                    if let cursor = reply.localCursor { UserDefaults.standard.set(cursor, forKey: cursorKey) }
                    if reply.pushRegistered == false, macCanPush, RelayRegistration.shared.needsRegistration(account) {
                        sent = nil
                        sync(force: true)
                    }
                    if reply.pushEnabled == true, !wanted.away,
                       reply.pushRegistered == false || !macCanPush { sync(force: true) }
                }
            } catch {}
            reporting = false
            if ok, API.shared === api { confirmed = (account, target) }
            time.end()
            if ok || wanted != target || API.shared !== api { report() }  // retry if the app moved on (e.g. backgrounded) while in flight
        }
    }
}

/// A short stretch of background time that ends exactly once, whether the work finishes or iOS runs out first.
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [self] in
            MainActor.assumeIsolated { end() }  // iOS calls this on the main thread
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
