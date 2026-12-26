import Foundation

// The data behind Prometheus's system surfaces: the Live Activities for a running turn and for the wake phrase, the Home
// Screen and Lock Screen widget, and the App Intents. Foundation only: the app, the widget extension and the Swift
// suites all link this file.
// Nothing here talks to the network. The app writes the widget snapshot into its own App Group folder on this phone.

// MARK: - Live Activity

/// One chat's turn on the Lock Screen and in the Dynamic Island. `ActivityAttributes` conformance is added in
/// AgentActivityKit.swift, which only the app and the widget extension compile.
struct AgentActivityAttributes: Codable, Hashable {
    /// The bot's profile id on the Mac (`default`, `research`).
    var profile: String
    /// The bot's display name.
    var botName: String
    /// The signed-in gateway's account id. A Lock Screen approval only goes to the gateway that asked for it.
    var account: String
    /// The app's Thermocline accent (`Thermocline.Accent.rawValue`) when the turn started.
    var accent: String
    /// Started from Sample Mode fixtures. Sample activities never register a push token.
    var sample: Bool

    struct ContentState: Codable, Hashable {
        enum Phase: String, Codable, CaseIterable {
            case working, approval, question, done, failed, stopped

            /// The turn is over and the activity has ended (or is about to).
            var isFinal: Bool { self == .done || self == .failed || self == .stopped }
            /// Hermes is waiting on the person.
            var needsYou: Bool { self == .approval || self == .question }
        }

        var phase: Phase
        /// Chat title. A new chat gets its title after the first reply, so it lives here and not in the attributes.
        var title: String
        /// The Mac's session id, nil until the first send creates it.
        var session: String?
        var step: Step
        var startedAt: Date
        /// Set once the turn is over, so the elapsed time stops.
        var endedAt: Date?
        var approval: Approval?
    }

    /// What the turn is doing right now.
    struct Step: Codable, Hashable {
        enum Kind: String, Codable {
            case sending, thinking, tool, waiting, reconnecting, offline, stopping, reply, error, stopped
        }
        var kind: Kind
        /// Short, human words: "Thinking", "Terminal", "Needs your approval".
        var title: String
        /// One line of detail, such as the command a tool is running. Never more than `AgentActivityMapper.detailLimit`.
        var detail: String?
    }

    /// A pending approval, with what the Lock Screen buttons need to answer it.
    struct Approval: Codable, Hashable {
        var requestId: String
        var runId: String
        var generation: Int?
        /// What Hermes wants to do, one line.
        var summary: String
        /// "Approve once" is offered only when Hermes lists `once` among the choices. Deny always is.
        var canApproveOnce: Bool
    }
}

/// The chat's live state, reduced to the facts the mapper needs. The app fills it from `ChatModel`.
struct TurnSnapshot: Equatable {
    struct Tool: Equatable {
        var name: String
        var preview: String
    }
    struct PendingApproval: Equatable {
        var requestId: String
        var runId: String
        var generation: Int?
        var description: String
        var command: String
        var choices: [String]
    }

    var running: Bool
    /// `ChatModel.status`: "Sending…", "Using terminal…", "Thinking…", bridge status text, or nil.
    var status: String?
    /// The most recent tool still running, if any.
    var tool: Tool?
    var approval: PendingApproval?
    var questionPending = false
    /// The run reached `run.completed` since this activity started.
    var completed = false
    /// The run failed, or the live connection gave up, since this activity started.
    var failed = false
    var error: String?
    var title: String?
    var session: String?
}

/// Which of the app's Live Activities iOS puts in the Dynamic Island when more than one runs: the one with the highest score.
/// The bridge's pushes carry the same scores for a turn (Bridge/bridge_live_activity.py).
enum AgentActivityRank {
    /// The wake phrase is on all day. Whatever a chat is doing goes before it.
    static let standby = 0.0
    static func of(_ phase: AgentActivityAttributes.ContentState.Phase) -> Double { phase.needsYou ? 100 : 50 }
}

enum AgentActivityMapper {
    static let detailLimit = 80
    static let titleLimit = 60
    static let untitled = "New chat"

    /// The Live Activity's content for a chat's current turn.
    static func state(_ turn: TurnSnapshot, startedAt: Date, now: Date = Date()) -> AgentActivityAttributes.ContentState {
        typealias State = AgentActivityAttributes.ContentState
        let title = chatTitle(turn.title)
        func make(_ phase: State.Phase, _ step: AgentActivityAttributes.Step,
                  approval: AgentActivityAttributes.Approval? = nil) -> State {
            State(phase: phase, title: title, session: turn.session, step: step, startedAt: startedAt,
                  endedAt: phase.isFinal ? max(now, startedAt) : nil, approval: approval)
        }
        guard turn.running else {
            if turn.failed {
                let reason = turn.error.flatMap { oneLine($0, limit: detailLimit) }
                return make(.failed, .init(kind: .error, title: "Failed", detail: reason))
            }
            if turn.completed { return make(.done, .init(kind: .reply, title: "Reply ready", detail: nil)) }
            return make(.stopped, .init(kind: .stopped, title: "Stopped", detail: nil))
        }
        if let pending = turn.approval {
            let summary = oneLine(pending.description, limit: detailLimit)
                ?? oneLine(pending.command, limit: detailLimit) ?? "Hermes wants to run a command."
            let approval = AgentActivityAttributes.Approval(
                requestId: pending.requestId, runId: pending.runId, generation: pending.generation, summary: summary,
                canApproveOnce: pending.choices.contains("once"))
            return make(.approval, .init(kind: .waiting, title: "Needs your approval", detail: summary), approval: approval)
        }
        if turn.questionPending {
            return make(.question, .init(kind: .waiting, title: "Hermes has a question", detail: nil))
        }
        // The chat sets "Waiting for your approval/answer" together with the request and keeps the line until the
        // next event. With no request left, it was answered: Hermes is working again.
        let status = turn.status.map(trimEllipsis) ?? ""
        if status == "Waiting for your approval" || status == "Waiting for your answer" {
            return make(.working, .init(kind: .thinking, title: "Working", detail: nil))
        }
        return make(.working, step(status: turn.status, tool: turn.tool))
    }

    /// The working step, from the running tool first and then the status line.
    static func step(status raw: String?, tool: TurnSnapshot.Tool?) -> AgentActivityAttributes.Step {
        if let tool {
            return .init(kind: .tool, title: toolTitle(tool.name), detail: oneLine(tool.preview, limit: detailLimit))
        }
        let status = raw.map(trimEllipsis)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch status {
        case "", "Thinking", "Working":
            return .init(kind: .thinking, title: "Thinking", detail: nil)
        case "Sending":
            return .init(kind: .sending, title: "Sending", detail: nil)
        case "Reconnecting":
            return .init(kind: .reconnecting, title: "Reconnecting", detail: nil)
        case "Stopping":
            return .init(kind: .stopping, title: "Stopping", detail: nil)
        case "A tool failed":
            return .init(kind: .tool, title: "A tool failed", detail: nil)
        default:
            break
        }
        if status.hasPrefix("Using ") {
            return .init(kind: .tool, title: toolTitle(String(status.dropFirst("Using ".count))), detail: nil)
        }
        if status.hasPrefix("Offline") {
            return .init(kind: .offline, title: "Offline", detail: "Waiting for a connection")
        }
        if status.hasPrefix("Waiting on ") {
            return .init(kind: .waiting, title: "Waiting", detail: oneLine(String(status.dropFirst("Waiting on ".count)), limit: detailLimit))
        }
        if let range = status.range(of: " · "), status.hasPrefix("Background task finished") {
            return .init(kind: .thinking, title: "Background task finished",
                         detail: oneLine(String(status[range.upperBound...]), limit: detailLimit))
        }
        // Hermes's own status text ("pondering", a kaomoji line): shown as it is, on one line.
        return .init(kind: .thinking, title: oneLine(status, limit: titleLimit) ?? "Thinking", detail: nil)
    }

    /// `web_search` -> "Web search", `terminal` -> "Terminal", `browser.navigate` -> "Browser navigate".
    static func toolTitle(_ raw: String) -> String {
        let words = raw.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ").joined(separator: " ")
        guard let first = words.first else { return "Tool" }
        return oneLine(first.uppercased() + words.dropFirst(), limit: titleLimit) ?? "Tool"
    }

    static func chatTitle(_ raw: String?) -> String {
        oneLine(raw ?? "", limit: titleLimit) ?? untitled
    }

    /// First non-empty line, whitespace collapsed, cut at `limit` characters with an ellipsis. Nil when empty.
    static func oneLine(_ text: String, limit: Int) -> String? {
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .first { !$0.isEmpty } ?? ""
        guard !line.isEmpty else { return nil }
        guard line.count > limit else { return line }
        return String(line.prefix(max(1, limit - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func trimEllipsis(_ s: String) -> String {
        var out = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while out.hasSuffix("…") || out.hasSuffix(".") { out.removeLast() }
        return out
    }
}

// MARK: - The wake phrase's Live Activity

/// Standby (docs/voice/STANDBY.md) in the Dynamic Island and on the Lock Screen: whether the phone listens for the wake phrase.
/// The phrase itself is not in here. Whoever picks up the phone can read the Lock Screen, and could then say it.
struct StandbyActivityAttributes: Codable, Hashable {
    /// The app's Thermocline accent when it started, as for a turn.
    var accent: String

    struct ContentState: Codable, Hashable {
        /// `starting`: the microphone or the detector is not ready, so it does not listen yet. `stopped`: only opening the app
        /// helps. `expired`: the last words of a card that is as old as iOS lets one get.
        enum Phase: String, Codable, CaseIterable { case starting, listening, conversation, call, interrupted, borrowed, stopped, expired }

        var phase: Phase
        /// When the app said so.
        var at: Date
        /// From then on nobody can be sure any more: no heartbeat came. Nil for words that stay true.
        var until: Date?

        func isStale(_ now: Date) -> Bool { until.map { now >= $0 } ?? false }
    }
}

extension StandbyActivityAttributes.ContentState {
    struct Words: Equatable { var title: String, detail: String }

    /// Only opening the app helps, or shows whether it still listens. `stale`: iOS says that this is out of date.
    func asksForHim(stale: Bool) -> Bool { phase == .stopped || stale && phase != .expired }

    /// Once it is out of date it claims nothing.
    func words(stale: Bool) -> Words {
        switch phase {
        case .stopped: return Words(title: "Wake phrase stopped listening", detail: "Open Prometheus to turn it back on.")
        case .expired:
            return Words(title: "Wake phrase was on at \(at.formatted(date: .omitted, time: .shortened))",
                         detail: "iOS hides this after 8 hours. Open Prometheus to show it again.")
        case _ where stale: return Words(title: "Wake phrase may have stopped", detail: "Open Prometheus to check.")
        case .starting: return Words(title: "Wake phrase is starting", detail: "Not ready yet.")
        case .listening: return Words(title: "Listening for your wake phrase", detail: "Say it to talk to Hermes.")
        case .conversation: return Words(title: "In a conversation", detail: "The wake phrase waits until it’s over.")
        case .call: return Words(title: "Wake phrase is paused", detail: "You’re on a call.")
        case .interrupted: return Words(title: "Wake phrase is paused", detail: "Another app has the microphone.")
        case .borrowed: return Words(title: "Wake phrase is paused", detail: "Voice mode or a recording is on.")
        }
    }
}

// MARK: - Widget snapshot

/// What the widget shows, written by the app to its App Group folder. Sample Mode writes a snapshot marked `sample`,
/// so the widget can say so; nothing in it leaves the phone.
struct WidgetSnapshot: Codable, Equatable {
    enum Gateway: String, Codable {
        case online, degraded, starting, down, unreachable, signIn, checking, signedOut

        var label: String {
            switch self {
            case .online: return "Online"
            case .degraded: return "Degraded"
            case .starting: return "Starting"
            case .down: return "Gateway down"
            case .unreachable: return "Unreachable"
            case .signIn: return "Sign in again"
            case .checking: return "Checking"
            case .signedOut: return "Not signed in"
            }
        }
        var isHealthy: Bool { self == .online }
        var isProblem: Bool { [.down, .unreachable, .signIn].contains(self) }

        /// The same reading as the app's connection badge (`ConnectionBadge.state`).
        static func reading(signedIn: Bool, checked: Bool, needsLogin: Bool, failed: Bool, phase: String?,
                            ok: Bool?, gatewayState: String?, diagnosticHealth: String? = nil) -> Gateway {
            guard signedIn else { return .signedOut }
            guard checked else { return .checking }
            if needsLogin { return .signIn }
            if failed { return .unreachable }
            guard let ok else { return .down }
            switch phase ?? "" {
            case "starting", "restarting", "draining", "waiting", "stopping": return .starting
            case "stopped", "unavailable": return .down
            default: break
            }
            let gateway = gatewayState?.lowercased() ?? ""
            if !ok || ["stopped", "down", "failed", "offline"].contains(gateway) { return .down }
            if ["degraded", "down"].contains(diagnosticHealth ?? "")
                || (!gateway.isEmpty && !["running", "healthy", "ok", "ready"].contains(gateway)) { return .degraded }
            return .online
        }
    }

    struct Chat: Codable, Equatable, Identifiable {
        enum State: String, Codable { case idle, working, approval, question }
        var profile: String
        var session: String
        var title: String
        var bot: String
        var lastActive: Date?
        var state: State = .idle
        var id: String { profile + "/" + session }
        var link: URL { AgentLinks.chat(profile: profile, session: session) }
    }

    var gateway: Gateway
    /// The gateway's short name, "frostbyte" for frostbyte.tail0000.ts.net.
    var gatewayName: String
    var checkedAt: Date?
    var sample: Bool
    var accent: String
    /// The bot a new message goes to by default (first bot listed).
    var defaultBot: String?
    var defaultBotName: String?
    var chats: [Chat]
    var savedAt: Date

    var running: Int { chats.filter { $0.state != .idle }.count }
    var needsYou: Int { chats.filter { $0.state == .approval || $0.state == .question }.count }

    static let maxChats = 8

    static func signedOut(now: Date = Date()) -> WidgetSnapshot {
        WidgetSnapshot(gateway: .signedOut, gatewayName: "", checkedAt: nil, sample: false, accent: "crown",
                       defaultBot: nil, defaultBotName: nil, chats: [], savedAt: now)
    }

    /// Placeholder for the widget gallery: invented, and never written to disk.
    static func preview(now: Date = Date()) -> WidgetSnapshot {
        WidgetSnapshot(gateway: .online, gatewayName: "studio", checkedAt: now, sample: true, accent: "crown",
                       defaultBot: "default", defaultBotName: "Hermes", chats: [
                        .init(profile: "default", session: "preview-1", title: "Refactor the upload queue", bot: "Hermes",
                              lastActive: now.addingTimeInterval(-60), state: .working),
                        .init(profile: "default", session: "preview-2", title: "Weekly status notes", bot: "Hermes",
                              lastActive: now.addingTimeInterval(-3600)),
                        .init(profile: "research", session: "preview-3", title: "Compare battery chemistries", bot: "Research",
                              lastActive: now.addingTimeInterval(-7200)),
                       ], savedAt: now)
    }

    /// The same snapshot without the volatile timestamps, so the app only reloads widgets when something visible changed.
    var meaningful: WidgetSnapshot {
        var copy = self
        copy.savedAt = .distantPast
        copy.checkedAt = nil
        return copy
    }
}

/// `widget.json` in the App Group folder. Written atomically by the app, read by the widget and the intents.
struct WidgetSnapshotStore {
    static let fileName = "widget.json"
    let root: URL

    var file: URL { root.appendingPathComponent(Self.fileName) }

    func read() -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(WidgetSnapshot.self, from: data)
    }

    func write(_ snapshot: WidgetSnapshot) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

// MARK: - Spoken status

/// What "Check Hermes" says.
enum AgentStatusSpeech {
    /// Chats counted as running only from a snapshot this fresh: older ones may describe finished turns.
    static let freshFor: TimeInterval = 15 * 60

    static func sentence(gateway: WidgetSnapshot.Gateway, snapshot: WidgetSnapshot?, now: Date = Date()) -> String {
        guard gateway != .signedOut, let snapshot else { return "Prometheus isn't signed in to a Hermes gateway." }
        let name = snapshot.sample ? "The sample gateway" : (snapshot.gatewayName.isEmpty ? "Your gateway" : snapshot.gatewayName)
        var parts: [String]
        switch gateway {
        case .online: parts = ["\(name) is online."]
        case .degraded: parts = ["\(name) is online but degraded."]
        case .starting: parts = ["\(name) is starting."]
        case .down: parts = ["\(name) is reachable, but Hermes is down."]
        case .unreachable: parts = ["\(name) isn't answering."]
        case .signIn: parts = ["\(name) needs you to sign in again."]
        case .checking: parts = ["Prometheus hasn't checked \(name) yet."]
        case .signedOut: parts = []
        }
        if now.timeIntervalSince(snapshot.savedAt) < freshFor {
            let needs = snapshot.needsYou, working = snapshot.running - snapshot.needsYou
            if needs > 0 { parts.append(needs == 1 ? "One chat is waiting for you." : "\(needs) chats are waiting for you.") }
            if working > 0 { parts.append(working == 1 ? "One chat is working." : "\(working) chats are working.") }
        }
        if snapshot.sample { parts.append("This is Sample Mode.") }
        return parts.joined(separator: " ")
    }
}

// MARK: - Links

/// `prometheus://` links the widgets and intents open. `AppModel.open(_:)` handles them.
enum AgentLinks {
    static let scheme = "prometheus"

    static func chat(profile: String, session: String) -> URL {
        build(["chat", profile, session])
    }

    /// A new chat with an empty composer, or with `text` in its draft. Nothing is sent.
    static func newChat(profile: String? = nil, text: String? = nil) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "new"
        if let profile, !profile.isEmpty { components.path = "/" + escape(profile) }
        if let text, !text.isEmpty { components.queryItems = [URLQueryItem(name: "text", value: text)] }
        return components.url ?? URL(string: "prometheus://new")!
    }

    static var open: URL { URL(string: "prometheus://open")! }

    private static func build(_ parts: [String]) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = parts[0]
        components.percentEncodedPath = "/" + parts.dropFirst().map(escape).joined(separator: "/")
        return components.url ?? open
    }

    private static func escape(_ part: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return part.addingPercentEncoding(withAllowedCharacters: allowed) ?? part
    }
}

// MARK: - Shared App Group location

enum AgentSurfaceGroup {
    /// `group.<bundle id>`, from Info.plist (`HMAppGroup`), the same group the Share extension uses.
    static var identifier: String {
        (Bundle.main.object(forInfoDictionaryKey: "HMAppGroup") as? String)
            .flatMap { $0.isEmpty || $0.hasPrefix("$(") ? nil : $0 } ?? "group.wtf.zayd.hermesmobile"
    }

    static var store: WidgetSnapshotStore? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier).map(WidgetSnapshotStore.init(root:))
    }
}
