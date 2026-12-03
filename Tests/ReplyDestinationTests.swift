import Foundation

private func check(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
    if !condition() { fatalError("FAILED (line \(line)): \(message)") }
}

@MainActor
func run() async {
    // These vectors are the same ones Tests/test_push.py computes with hashlib: the phone's local notification id
    // and the bridge's apns-collapse-id must be identical or the two notifications stack instead of replacing.
    let plain = ReplyDestination(account: "acc", profile: "bot", session: "ses")
    check(plain.identifier == "3:acc3:bot3:ses", "identifier \(plain.identifier)")
    check(plain.collapseID == "3b1043bc7d2eb559cf842dd27e8ac766", "collapse id \(plain.collapseID)")
    let accented = ReplyDestination(account: "é", profile: "b", session: "s")
    check(accented.identifier == "2:é1:b1:s", "byte counts: \(accented.identifier)")
    check(accented.collapseID == "c6ebd2da4a683766293d4142060abb68", "accented collapse id \(accented.collapseID)")
    let real = ReplyDestination(account: String(repeating: "9f", count: 32), profile: "frostbyte", session: "20260101_000000_abcdef")
    check(real.collapseID.utf8.count <= 64 && real.collapseID.utf8.count == 32, "fits the APNs limit")
    check(real.collapseID != ReplyDestination(account: real.account, profile: real.profile, session: "other").collapseID, "chats differ")

    // A tap opens the chat named by the notification's userInfo. The bridge's push payload carries the same keys
    // at its top level (bridge_push.alert_payload); its --push-test payload has none and must open nothing.
    let push: [AnyHashable: Any] = ["aps": ["alert": ["title": "Plate J", "subtitle": "Frost", "body": "Done."],
                                            "badge": 2, "thread-id": real.identifier, "interruption-level": "active"],
                                    "account": real.account, "profile": "frostbyte", "session": real.session,
                                    "kind": "reply"]
    check(ReplyDestination(userInfo: push) == real, "a push opens its chat")
    for kind in ["failure", "approval", "question", "task"] {
        var other = push
        other["kind"] = kind
        check(ReplyDestination(userInfo: other) == real, "a \(kind) push opens its chat too")
    }
    check(ReplyDestination(userInfo: real.userInfo) == real, "a local notification round-trips")
    check(ReplyDestination(userInfo: ["aps": ["alert": ["title": "Prometheus"]]]) == nil, "the test push opens no chat")
    check(ReplyDestination(userInfo: ["account": "a", "profile": "", "session": "s"]) == nil, "an empty field opens nothing")
    check(ReplyDestination(userInfo: ["account": "a", "profile": 7, "session": "s"]) == nil, "a wrong type opens nothing")

    // In the foreground only the chat on screen keeps its notifications to itself.
    let other = ReplyDestination(account: real.account, profile: "frostbyte", session: "another-chat")
    check(!ForegroundPolicy.shows(real, visibleChat: real), "the chat on screen gets no banner")
    check(ForegroundPolicy.shows(other, visibleChat: real), "another chat's reply shows while you read this one")
    check(ForegroundPolicy.shows(real, visibleChat: nil), "no chat on screen (inbox, Status): shown")
    check(ForegroundPolicy.shows(nil, visibleChat: real), "a push without a chat (--push-test): shown")
    let elsewhere = ReplyDestination(account: "another-gateway", profile: "frostbyte", session: real.session)
    check(ForegroundPolicy.shows(elsewhere, visibleChat: real), "the same chat id on another gateway is another chat")
    check(ForegroundPolicy.shows(real, visibleChat: real, away: true), "a reply to the last visible chat still shows while away")

    let compressed = ReplyDestination(account: real.account, profile: real.profile, session: "tip")
    check(!ForegroundPolicy.shows(compressed, visibleChat: real, root: real.session), "the same compression lineage is on screen")
    check(ForegroundPolicy.shows(compressed, visibleChat: real, away: true, root: real.session), "inactive never hides the same lineage")
    check(ForegroundPolicy.shows(compressed, visibleChat: other, root: real.session), "a different lineage still alerts")
    check(ForegroundPolicy.matches(real, chat: compressed, visibleRoot: real.session, thread: nil),
          "an earlier segment is removed after resolving the current chat")
    check(ForegroundPolicy.matches(other, chat: compressed, visibleRoot: real.session, thread: real.identifier),
          "notifications from a sibling segment are identified by thread")
    check(!ForegroundPolicy.matches(elsewhere, chat: compressed, visibleRoot: real.session, thread: elsewhere.identifier),
          "another gateway's alerts survive cleanup")
    check(ForegroundPolicy.presentation(shows: true, passive: true) == .quiet, "passive foreground delivery is list only")
    check(ForegroundPolicy.presentation(shows: false, passive: true) == .hidden, "visible chat stays suppressed")
    check(ForegroundPolicy.presentation(shows: true, passive: false) == .alert, "ordinary alerts show banners")
    let local = #"{"kind":"task","profile":"bot","session":"s","chat":"bot/s","title":"Task","body":"Done","key":"event"}"#
    check((try? JSONDecoder().decode(LocalPushEvent.self, from: Data(local.utf8)))?.quiet == nil,
          "older bridge events decode without quiet")
    let passive = local.dropLast() + #","quiet":true}"#
    check((try? JSONDecoder().decode(LocalPushEvent.self, from: Data(passive.utf8)))?.quiet == true,
          "quiet local feed events preserve their interruption level")
    check(real.eventID("turn:question:1") != real.eventID("turn:question:2"), "two questions in one chat are separate alerts")
    check(real.eventID("turn:question:1") == real.eventID("turn:question:1"), "a replay uses the same id")

    // What each local notification says (only when the Mac can't push; the bridge writes its own).
    check(ReplyEvent.question.title(bot: "Frost") == "Frost has a question", "question title")
    check(ReplyEvent.question.fallback == "Open the chat to answer.", "question body")
    check(ReplyEvent.approval.title(bot: "Frost") == "Frost needs your approval", "approval title")
    check(ReplyEvent.failure.title(bot: "Frost") == "Frost could not finish", "failure title")
    check(ReplyEvent.reply.title(bot: "Frost") == "Frost", "a quick reply is just the bot's name")
    check(ReplyEvent.reply.title(bot: "Frost", worked: 125) == "Frost finished · 2 min", "a long reply says how long")
    check(ReplyEvent.reply.fallback == "Your reply is ready.", "reply body")
    check(ReplyEvent.reply.endsRun && ReplyEvent.failure.endsRun, "outcomes end the run")
    check(!ReplyEvent.question.endsRun && !ReplyEvent.approval.endsRun, "prompts leave the run going")

    // A chat that leaves the screen after another appeared must not clear the newcomer's claim.
    let notifier = ReplyNotifier.shared
    let oldView = UUID(), newView = UUID()
    notifier.watch(other, owner: oldView)
    notifier.watch(other, owner: newView)
    notifier.unwatch(owner: oldView)
    check(notifier.visibleChat == other, "an old view cannot clear another tab showing the same chat")
    notifier.unwatch(owner: newView)
    check(notifier.visibleChat == nil, "leaving clears it")
    // Routing a tap: the chat named by the push opens on its own (not stacked on whatever was open), on the
    // gateway signed in now; a push from a gateway this phone no longer knows opens nothing.
    let server = URL(string: "https://mac.example.invalid")!
    API.activate(GatewayLogin(server: server, token: UUID().uuidString))
    let app = AppModel()
    let account = API.shared.accountID!
    app.inboxPath = [ChatRef(profile: "default", sessionId: "reading-this")]
    let tapped = ReplyDestination(userInfo: ["aps": ["alert": ["title": "Plate J"]], "account": account,
                                             "profile": "frostbyte", "session": "20261129_120000_abcdef", "kind": "task"])!
    check(tapped.open(in: app), "a tap on this gateway's notification opens")
    check(app.inboxPath == [ChatRef(profile: "frostbyte", sessionId: "20261129_120000_abcdef")],
          "it opens exactly that chat: \(app.inboxPath)")
    let stranger = ReplyDestination(account: "unknown-gateway", profile: "frostbyte", session: "s")
    check(!stranger.open(in: app), "a gateway this phone doesn't know opens nothing")
    check(app.inboxPath == [ChatRef(profile: "frostbyte", sessionId: "20261129_120000_abcdef")], "and changes nothing")

    // Hermes's "say nothing" tokens never become a notification, and a real answer is never taken for one
    // (the same cases as Tests/test_silence.py).
    check(Silence.visibleReply("    code\nNO_REPLY\n\u{2060}") == "    code", "keep indentation and skip invisible last line")
    check(Silence.visibleReply("Done.\n[SI\u{200b}LENT]") == "Done.", "strip trailing marker")
    check(Silence.visibleReply(String(repeating: " ", count: 50) + "[SILENT]") == "", "padded marker")
    check(API.AutoProjectFailure.from(status: 409, code: "no_chats") == .noChats, "empty project refresh")
    for quiet in ["[SILENT]", " `[SILENT]` ", "NO_REPLY", "[ silent ]", "\u{FEFF}[SILENT]", "```\n[SILENT]\n```",
                  "*NO_REPLY*", "[SILENT].", "[静默]"] {
        check(Silence.isSilent(quiet), "silence: \(quiet.debugDescription)")
    }
    for answer in ["", "Silent.", "No reply.", "no reply", "SILENT", "沉默", "Silent retry succeeded.",
                   "[SILENT] mode is now on.\n\n1. Printer fan off", "[SILENT] nothing new this tick",
                   "I replied with [SILENT] last time, but this is real.", "Here is the answer.\n\nNO_REPLY"] {
        check(!Silence.isSilent(answer), "an answer: \(answer.debugDescription)")
    }
    print("Reply destination, tap routing, foreground policy and notification copy tests passed")
}

@main
enum ReplyDestinationTests {
    static func main() async { await run() }
}
