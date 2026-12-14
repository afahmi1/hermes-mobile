import Foundation

/// The system surfaces' data: a chat's turn mapped to Live Activity content (phase, step, approval, title, elapsed
/// end), the widget's gateway reading (the same rules as the app's connection badge), the snapshot file round trip,
/// the `prometheus://` links the widget and intents open, and what "Check Hermes" says.
@main
struct AgentSurfacesTests {
    static var failures = 0
    static func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
        if !ok() { failures += 1; print("FAIL line \(line): \(what)") }
    }

    typealias Phase = AgentActivityAttributes.ContentState.Phase

    static func turn(_ status: String? = nil, running: Bool = true) -> TurnSnapshot {
        TurnSnapshot(running: running, status: status, title: "Plate B", session: "20261214_1")
    }

    static func main() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = start.addingTimeInterval(95)
        func state(_ t: TurnSnapshot) -> AgentActivityAttributes.ContentState {
            AgentActivityMapper.state(t, startedAt: start, now: now)
        }

        // Working steps from the chat's status line.
        let cases: [(String?, AgentActivityAttributes.Step.Kind, String)] = [
            (nil, .thinking, "Thinking"),
            ("Thinking…", .thinking, "Thinking"),
            ("Working…", .thinking, "Thinking"),
            ("Sending…", .sending, "Sending"),
            ("Using web search…", .tool, "Web search"),
            ("Using terminal…", .tool, "Terminal"),
            ("Reconnecting…", .reconnecting, "Reconnecting"),
            ("Offline · waiting for connection…", .offline, "Offline"),
            ("Stopping…", .stopping, "Stopping"),
            ("A tool failed", .tool, "A tool failed"),
            ("Waiting on Index the repo…", .waiting, "Waiting"),
            ("Background task finished · Index the repo", .thinking, "Background task finished"),
            ("pondering...", .thinking, "pondering"),
        ]
        for (status, kind, title) in cases {
            let s = state(turn(status))
            check(s.phase == .working, "\(status ?? "nil") is working, got \(s.phase)")
            check(s.step.kind == kind, "\(status ?? "nil") kind \(kind), got \(s.step.kind)")
            check(s.step.title == title, "\(status ?? "nil") title \(title.debugDescription), got \(s.step.title.debugDescription)")
            check(s.endedAt == nil, "a running turn has no end time")
            check(s.title == "Plate B" && s.session == "20261214_1" && s.startedAt == start, "title, session and start carried")
        }
        check(state(turn("Waiting on Index the repo…")).step.detail == "Index the repo", "waiting names what it waits on")
        check(state(turn("Background task finished · Index the repo")).step.detail == "Index the repo", "finished task named")

        // A running tool wins over the status line, and its preview (the command) is one line, cut short.
        var t = turn("Using terminal…")
        let command = "git push origin feat/thermocline && " + String(repeating: "x", count: 120) + "\nsecond line"
        t.tool = .init(name: "terminal", preview: "  " + command)
        var s = state(t)
        check(s.step.kind == .tool && s.step.title == "Terminal", "tool step from the running tool")
        check(s.step.detail?.hasPrefix("git push origin feat/thermocline") == true, "detail is the command")
        check((s.step.detail?.count ?? 0) <= AgentActivityMapper.detailLimit, "detail capped at the limit")
        check(s.step.detail?.hasSuffix("…") == true, "a cut detail ends with an ellipsis")
        check(s.step.detail?.contains("second line") == false, "only the first line")
        t.tool = .init(name: "browser.navigate", preview: "")
        check(state(t).step.title == "Browser navigate" && state(t).step.detail == nil, "dotted tool name, empty preview")

        // An approval: the request's summary, the ids the Lock Screen buttons need, and "once" only when offered.
        t = turn("Waiting for your approval")
        t.approval = .init(requestId: "req-1", runId: "turn_1", generation: 3, description: "Push four commits.\nMore",
                           command: "git push", choices: ["once", "session", "deny"])
        s = state(t)
        check(s.phase == .approval && s.phase.needsYou, "approval phase")
        check(s.step.title == "Needs your approval" && s.step.detail == "Push four commits.", "approval step and summary")
        check(s.approval == .init(requestId: "req-1", runId: "turn_1", generation: 3, summary: "Push four commits.",
                                  canApproveOnce: true), "approval ids carried: \(String(describing: s.approval))")
        t.approval?.choices = ["deny"]
        check(state(t).approval?.canApproveOnce == false, "no Allow once when Hermes doesn't offer it")
        t.approval?.description = "   "
        check(state(t).approval?.summary == "git push", "summary falls back to the command")
        t.approval?.command = ""
        check(state(t).approval?.summary == "Hermes wants to run a command.", "and then to a plain sentence")

        // Answered: the status line still says "Waiting for…" until the next event, but nothing is pending.
        let answered = state(turn("Waiting for your approval"))
        check(answered.phase == .working && answered.approval == nil && answered.step.title == "Working",
              "answered approval reads as working, got \(answered.phase) \(answered.step.title)")
        check(state(turn("Waiting for your answer")).phase == .working, "answered question reads as working")

        // A question.
        t = turn("Waiting for your answer")
        t.questionPending = true
        check(state(t).phase == .question && state(t).step.title == "Hermes has a question", "question phase")

        // Outcomes once the turn stops.
        t = turn(nil, running: false)
        t.completed = true
        s = state(t)
        check(s.phase == .done && s.step.title == "Reply ready" && s.endedAt == now, "done, ended now")
        t = turn(nil, running: false)
        t.failed = true
        t.error = "Provider returned 529: overloaded\nTraceback…"
        s = state(t)
        check(s.phase == .failed && s.step.detail == "Provider returned 529: overloaded", "failed with the first line")
        check(state(turn(nil, running: false)).phase == .stopped, "neither: stopped")
        t.completed = true
        check(state(t).phase == .failed, "a failure after the start outranks an earlier completion tick")
        check(AgentActivityMapper.state(t, startedAt: now, now: start).endedAt == now, "end never before the start")
        check(Phase.allCases.filter(\.isFinal) == [.done, .failed, .stopped], "final phases")

        // Titles.
        var untitled = turn()
        untitled.title = nil
        check(state(untitled).title == "New chat", "untitled chat")
        untitled.title = "  Plan\nthe week "
        check(state(untitled).title == "Plan", "first line of a title")
        untitled.title = String(repeating: "word ", count: 30)
        check(state(untitled).title.count <= AgentActivityMapper.titleLimit, "title capped")

        // Content state survives JSON (ActivityKit and APNs carry it as JSON).
        let encoded = try JSONEncoder().encode(s)
        let decoded = try JSONDecoder().decode(AgentActivityAttributes.ContentState.self, from: encoded)
        check(decoded == s, "content state round trip")
        check(encoded.count < 4096, "content state fits an APNs payload")

        // The bridge's Live Activity push (Bridge/bridge_live_activity.py) writes this exact state. ActivityKit decodes
        // it with Foundation's default date strategy: seconds since 2001, not the Unix epoch.
        let fixture = try Data(contentsOf: URL(fileURLWithPath: "Tests/fixtures/live-activity-content-state.json"))
        let pushed = try JSONDecoder().decode(AgentActivityAttributes.ContentState.self, from: fixture)
        check(pushed.phase == .approval && pushed.title == "Plate B" && pushed.session == "20261214_1", "bridge state")
        check(pushed.startedAt == Date(timeIntervalSince1970: 1_800_000_000 - 95), "bridge start time: \(pushed.startedAt)")
        check(pushed.endedAt == nil, "a waiting turn has no end")
        check(pushed.approval == .init(requestId: "req-1", runId: "turn_abc", generation: 3, summary: "Push four commits.",
                                       canApproveOnce: true), "bridge approval ids")
        check(pushed.step == .init(kind: .waiting, title: "Needs your approval", detail: "Push four commits."), "bridge step")

        // Gateway reading: the connection badge's rules.
        typealias G = WidgetSnapshot.Gateway
        func read(signedIn: Bool = true, checked: Bool = true, needsLogin: Bool = false, failed: Bool = false,
                  phase: String? = nil, ok: Bool? = true, gateway: String? = "running", diagnostic: String? = nil) -> G {
            .reading(signedIn: signedIn, checked: checked, needsLogin: needsLogin, failed: failed, phase: phase, ok: ok,
                     gatewayState: gateway, diagnosticHealth: diagnostic)
        }
        check(read() == .online, "online")
        check(read(signedIn: false) == .signedOut, "signed out")
        check(read(checked: false) == .checking, "checking")
        check(read(needsLogin: true) == .signIn, "sign in")
        check(read(failed: true) == .unreachable, "unreachable")
        check(read(ok: nil) == .down, "no health answer")
        check(read(phase: "restarting") == .starting, "restarting")
        check(read(phase: "stopped") == .down, "stopped")
        check(read(ok: false) == .down, "health not ok")
        check(read(gateway: "Failed") == .down, "gateway failed")
        check(read(gateway: "booting") == .degraded, "unknown gateway state")
        check(read(diagnostic: "degraded") == .degraded, "diagnostic degraded")
        check(read(gateway: nil) == .online, "older bridge without a gateway state")
        check(G.online.isHealthy && G.unreachable.isProblem && !G.starting.isProblem, "health flags")

        // Snapshot file round trip in a temporary App Group folder.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-surfaces-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WidgetSnapshotStore(root: root)
        check(store.read() == nil, "no snapshot before the app writes one")
        var snap = WidgetSnapshot.preview(now: Date(timeIntervalSince1970: 1_800_000_000))
        snap.chats[1].state = .approval
        try store.write(snap)
        check(store.read() == snap, "snapshot round trip")
        check(snap.running == 2 && snap.needsYou == 1, "running and waiting counts")
        var later = snap
        later.savedAt = later.savedAt.addingTimeInterval(60)
        later.checkedAt = later.savedAt
        check(later.meaningful == snap.meaningful, "timestamps alone don't count as a change")
        later.chats[0].title = "Renamed"
        check(later.meaningful != snap.meaningful, "a renamed chat does")
        try Data("not json".utf8).write(to: store.file)
        check(store.read() == nil, "a damaged file reads as no snapshot")
        let signedOut = WidgetSnapshot.signedOut(now: Date())
        check(signedOut.gateway == .signedOut && signedOut.chats.isEmpty && !signedOut.sample, "signed-out snapshot")

        // Links the widget and intents open, as AppModel.open(_:) reads them.
        func parts(_ url: URL) -> [String] {
            ([url.host ?? ""] + url.pathComponents.filter { $0 != "/" }).filter { !$0.isEmpty }
        }
        let chat = AgentLinks.chat(profile: "default", session: "20261214_1")
        check(chat.absoluteString == "prometheus://chat/default/20261214_1", "chat link: \(chat)")
        let odd = AgentLinks.chat(profile: "research", session: "a b/c?d")
        check(parts(odd) == ["chat", "research", "a b", "c?d"] || parts(odd) == ["chat", "research", "a b/c?d"],
              "odd session ids survive: \(parts(odd))")
        check(!odd.absoluteString.contains("?d"), "a question mark in a session id is escaped")
        let new = AgentLinks.newChat(profile: "default", text: "Summarise the day & plan")
        check(parts(new) == ["new", "default"], "new chat link: \(new)")
        let text = URLComponents(url: new, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "text" }?.value
        check(text == "Summarise the day & plan", "draft text carried exactly: \(String(describing: text))")
        check(AgentLinks.newChat().absoluteString == "prometheus://new", "bare new chat")
        check(snap.chats[0].link == AgentLinks.chat(profile: "default", session: "preview-1"), "chat row link")

        // What "Check Hermes" says.
        let fresh = WidgetSnapshot(gateway: .online, gatewayName: "frostbyte", checkedAt: nil, sample: false, accent: "crown",
                                   defaultBot: "default", defaultBotName: "Hermes", chats: snap.chats, savedAt: now)
        check(AgentStatusSpeech.sentence(gateway: .online, snapshot: fresh, now: now)
              == "frostbyte is online. One chat is waiting for you. One chat is working.",
              "status sentence: \(AgentStatusSpeech.sentence(gateway: .online, snapshot: fresh, now: now))")
        check(AgentStatusSpeech.sentence(gateway: .unreachable, snapshot: fresh, now: now.addingTimeInterval(3600))
              == "frostbyte isn't answering.", "stale snapshot: no chat counts")
        check(AgentStatusSpeech.sentence(gateway: .signedOut, snapshot: fresh, now: now)
              == "Prometheus isn't signed in to a Hermes gateway.", "signed out")
        var sample = fresh
        sample.sample = true
        check(AgentStatusSpeech.sentence(gateway: .online, snapshot: sample, now: now).hasSuffix("This is Sample Mode."),
              "sample mode says so")
        for sentence in [AgentStatusSpeech.sentence(gateway: .down, snapshot: fresh, now: now),
                         AgentStatusSpeech.sentence(gateway: .signIn, snapshot: fresh, now: now)] {
            check(!sentence.contains("\u{2014}"), "no em dashes in spoken copy")
        }

        if failures > 0 {
            print("AgentSurfaces: \(failures) failures")
            exit(1)
        }
        print("AgentSurfaces: turn mapping, approvals, outcomes, gateway reading, snapshot store, links and spoken status passed")
    }
}
