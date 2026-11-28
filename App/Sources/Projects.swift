import Foundation
import Observation

// Read-only Projects, schema V1 from GET /m/projects. Nothing here is persisted: the model lives
// in the Projects view and goes away with it (and with sign-out, which removes the tab).

enum RootKind: String, Hashable {
    case repo, vault, other
}

struct ProjectRoot: Decodable, Hashable, Identifiable {
    let id: String
    let label: String
    let kind: RootKind

    private enum CodingKeys: String, CodingKey { case id, label, kind }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        kind = RootKind(rawValue: try c.decode(String.self, forKey: .kind)) ?? .other
    }
}

struct ProjectSource: Decodable, Hashable {
    let provider: String
    let source: String
}

struct ProjectFileRef: Decodable, Hashable {
    let root: String
    let path: String
}

struct Project: Decodable, Hashable, Identifiable {
    let id: String
    let title: String
    let summary: String?
    let botIds: [String]
    let sources: [ProjectSource]
    let relatedFiles: [ProjectFileRef]
    /// True for projects made in the app (editable/archivable); catalog projects are read-only.
    let managed: Bool
    /// Set for Hermes's own Projects (the desktop app's), which the Mac reads from Hermes. Read-only here.
    let hermes: HermesProjectInfo?
    /// Set for projects Hermes made itself (Build 54): origin "chat" (asked for) or "spotted" (noticed).
    let auto: AutoProjectInfo?
    /// Build 59: when (and how) Hermes last grew this project on its own. Shown as "Updated by Hermes" until he opens it.
    let updated: ProjectGrowthMark?

    private enum CodingKeys: String, CodingKey {
        case id, title, summary, sources, managed, hermes, auto, updated
        case botIds = "bot_ids", relatedFiles = "related_files"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        botIds = try c.decodeIfPresent([String].self, forKey: .botIds) ?? []
        sources = try c.decodeIfPresent([ProjectSource].self, forKey: .sources) ?? []
        relatedFiles = try c.decodeIfPresent([ProjectFileRef].self, forKey: .relatedFiles) ?? []
        managed = (try? c.decodeIfPresent(Bool.self, forKey: .managed)) ?? false
        hermes = try? c.decodeIfPresent(HermesProjectInfo.self, forKey: .hermes)
        auto = try? c.decodeIfPresent(AutoProjectInfo.self, forKey: .auto)
        updated = try? c.decodeIfPresent(ProjectGrowthMark.self, forKey: .updated)
    }
}

/// What Hermes changed in a project on its own (chats it linked, files it kept, fields it refreshed), and when.
struct ProjectGrowthMark: Decodable, Hashable {
    let at: Double
    let chats: Int
    let files: Int
    let fields: [String]

    private enum CodingKeys: String, CodingKey { case at, chats, files, fields }
    init(at: Double, chats: Int = 0, files: Int = 0, fields: [String] = []) {
        self.at = at; self.chats = chats; self.files = files; self.fields = fields
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = try c.decode(Double.self, forKey: .at)
        chats = max(0, (try? c.decodeIfPresent(Int.self, forKey: .chats)) ?? 0)
        files = max(0, (try? c.decodeIfPresent(Int.self, forKey: .files)) ?? 0)
        fields = ((try? c.decodeIfPresent([String].self, forKey: .fields)) ?? []).filter { Self.names[$0] != nil }
    }

    private static let names = ["rules": "rules", "instructions": "instructions", "context": "Context.md",
                                "title": "title", "summary": "summary"]

    /// "Linked 2 chats, kept 1 file, refreshed rules and Context.md". Fixed words only.
    var line: String {
        var parts: [String] = []
        if chats > 0 { parts.append(chats == 1 ? "linked 1 chat" : "linked \(chats) chats") }
        if files > 0 { parts.append(files == 1 ? "kept 1 file" : "kept \(files) files") }
        let refreshed = fields.compactMap { Self.names[$0] }
        if !refreshed.isEmpty {
            let list = refreshed.count == 1 ? refreshed[0]
                : refreshed.dropLast().joined(separator: ", ") + " and " + refreshed[refreshed.count - 1]
            parts.append("refreshed " + list)
        }
        guard let first = parts.first else { return "Updated from your recent chats" }
        let joined = ([first.prefix(1).uppercased() + first.dropFirst()] + parts.dropFirst()).joined(separator: ", ")
        return joined
    }
}

/// When he last opened each project on this phone, so "Updated by Hermes" shows only for changes he hasn't seen.
enum ProjectSeen {
    static let key = "hm.projects.seenGrowth"

    private static func id(_ project: String, account: String?) -> String { (account ?? "-") + "|" + project }

    static func isUnseen(_ mark: ProjectGrowthMark?, project: String, account: String?, defaults: UserDefaults = .standard) -> Bool {
        guard let mark else { return false }
        let seen = (defaults.dictionary(forKey: key) as? [String: Double]) ?? [:]
        return mark.at > (seen[id(project, account: account)] ?? 0)
    }

    static func markSeen(_ mark: ProjectGrowthMark?, project: String, account: String?, defaults: UserDefaults = .standard) {
        guard let mark else { return }
        var seen = (defaults.dictionary(forKey: key) as? [String: Double]) ?? [:]
        let k = id(project, account: account)
        guard mark.at > (seen[k] ?? 0) else { return }
        seen[k] = mark.at
        if seen.count > 400 {  // old accounts and projects: keep the newest
            seen = Dictionary(uniqueKeysWithValues: seen.sorted { $0.value > $1.value }.prefix(300).map { ($0.key, $0.value) })
        }
        defaults.set(seen, forKey: key)
    }
}

/// What "Make a project" made or updated: the bridge's job result.
struct MadeProject: Decodable, Hashable {
    let id: String
    let title: String
    /// created, updated, linked or exists
    let action: String
    let chats: Int
    let files: Int
    let rules: Bool
    let instructions: Bool
    let context: Bool

    private enum CodingKeys: String, CodingKey { case id = "project_id", title, action, chats, files, rules, instructions, context }
    init(id: String, title: String, action: String = "created", chats: Int = 0, files: Int = 0,
         rules: Bool = false, instructions: Bool = false, context: Bool = false) {
        self.id = id; self.title = title; self.action = action; self.chats = chats; self.files = files
        self.rules = rules; self.instructions = instructions; self.context = context
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        action = (try? c.decodeIfPresent(String.self, forKey: .action)) ?? "created"
        chats = max(0, (try? c.decodeIfPresent(Int.self, forKey: .chats)) ?? 0)
        files = max(0, (try? c.decodeIfPresent(Int.self, forKey: .files)) ?? 0)
        rules = (try? c.decodeIfPresent(Bool.self, forKey: .rules)) ?? false
        instructions = (try? c.decodeIfPresent(Bool.self, forKey: .instructions)) ?? false
        context = (try? c.decodeIfPresent(Bool.self, forKey: .context)) ?? false
    }

    var headline: String {
        switch action {
        case "created": "Made from your chat"
        case "exists": "Already a project"
        default: "Updated from your chat"
        }
    }

    /// "Hermes filled in rules, instructions, Context.md and 3 files, and linked 2 chats." Fixed words only.
    var line: String {
        var filled: [String] = []
        if rules { filled.append("rules") }
        if instructions { filled.append("instructions") }
        if context { filled.append("Context.md") }
        if files > 0 { filled.append(files == 1 ? "1 file" : "\(files) files") }
        let list = filled.count <= 1 ? filled.joined()
            : filled.dropLast().joined(separator: ", ") + " and " + filled[filled.count - 1]
        let linked = chats > 0 ? (chats == 1 ? "linked 1 chat" : "linked \(chats) chats") : ""
        switch (list.isEmpty, linked.isEmpty) {
        case (false, false): return "Hermes filled in \(list), and \(linked)."
        case (false, true): return "Hermes filled in \(list)."
        case (true, false): return "Hermes " + linked + "."
        case (true, true): return action == "exists" ? "This chat is already in this project." : "Hermes made this project from your chat."
        }
    }
}

/// A project Hermes made from chats, with how it came to be and whether he has kept or dismissed it yet.
struct AutoProjectInfo: Decodable, Hashable {
    let origin: String
    let state: String
    let chats: Int
    let days: Int
    let created: Double
    var isSpotted: Bool { state == "spotted" }
}

/// A project from Hermes itself: chats belong to it when they run inside its folders.
struct HermesProjectInfo: Decodable, Hashable {
    /// The main folder's name (never its path).
    let folder: String?
    let folders: Int
    let chats: Int?

    var line: String {
        var parts: [String] = []
        if let folder, !folder.isEmpty { parts.append(folder) }
        if folders > 1 { parts.append("\(folders) folders") }
        if let chats { parts.append(chats == 1 ? "1 chat" : "\(chats) chats") }
        return parts.isEmpty ? "Hermes project" : parts.joined(separator: " · ")
    }
}

struct HermesProjectChats: Decodable {
    let data: [SessionSummary]
    /// False when the project's folder is gone from the Mac, so a new chat can't start there.
    let canStart: Bool
    let folder: String?

    private enum CodingKeys: String, CodingKey { case data, folder, canStart = "can_start" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        data = (try? c.decode([SessionSummary].self, forKey: .data)) ?? []
        canStart = (try? c.decode(Bool.self, forKey: .canStart)) ?? false
        folder = try? c.decodeIfPresent(String.self, forKey: .folder)
    }
}

/// Why Projects could not load. Messages are fixed text: server error bodies and paths are never shown.
enum ProjectsFailure: Error, Equatable {
    case bridgeTooOld, unsupportedVersion, unavailable, malformed, network, signedOut

    static func fromHTTP(_ status: Int) -> ProjectsFailure {
        switch status {
        case 404: .bridgeTooOld
        case 401: .signedOut
        default: .unavailable
        }
    }

    static func classify(_ error: Error) -> ProjectsFailure {
        switch error {
        case let f as ProjectsFailure: return f
        case is DecodingError: return .malformed
        default: return .network  // URLError and anything unexpected; API.projects() maps APIError first
        }
    }

    /// The Mac's bridge (or this app) is on a different version: friendly upgrade panel.
    var isUpgrade: Bool { self == .bridgeTooOld || self == .unsupportedVersion }

    var title: String {
        switch self {
        case .bridgeTooOld: "Update the Mac bridge"
        case .unsupportedVersion: "Projects version mismatch"
        case .signedOut: "Sign in again"
        case .unavailable: "Projects unavailable"
        case .malformed: "Unreadable response"
        case .network: "Can't reach Hermes"
        }
    }

    var message: String {
        switch self {
        case .bridgeTooOld: "The Hermes bridge on your Mac doesn't support Projects yet. Update it, then try again."
        case .unsupportedVersion: "The bridge and this app use different Projects versions. Update whichever is older, then try again."
        case .signedOut: "Your session ended. Sign in to Hermes again."
        case .unavailable: "The bridge couldn't list projects right now. Try again in a moment."
        case .malformed: "The bridge sent a response this app couldn't read. Try again."
        case .network: "Check your connection and the bridge address, then try again."
        }
    }
}

enum SafeRelativePath {
    /// Match the bridge's relative-reference contract; never rewrite the referenced filename.
    static func normalize(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.utf8.count <= 512, !raw.hasPrefix("~"),
              raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.rangeOfCharacter(from: CharacterSet(charactersIn: ":\\%#?")) == nil else { return nil }
        guard !raw.unicodeScalars.contains(where: { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: true
            default: false
            }
        }), !raw.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
            $0.isEmpty || $0 == "." || $0 == ".."
        }) else { return nil }
        return raw
    }
}

struct DisplayReference: Hashable, Identifiable {
    let rootID: String
    let rootName: String
    let kind: RootKind
    let path: String
    var copyText: String { "\(rootID): \(path)" }
    var id: String { copyText }
}

struct BotLink: Hashable, Identifiable {
    let id: String
    let displayName: String
    /// Only a known, reachable bot can open BotDetailView.
    let bot: Bot?
    var isLinkable: Bool { bot != nil }
}

struct ProjectsSnapshot: Equatable {
    let configured: Bool
    let roots: [ProjectRoot]
    let projects: [Project]

    private struct Version: Decodable { let schema_version: Int }
    private struct Wire: Decodable {
        let configured: Bool
        let roots: [ProjectRoot]
        let projects: [Project]
    }

    static func decode(_ data: Data) throws -> ProjectsSnapshot {
        let decoder = JSONDecoder()
        guard data.count <= 256 * 1024, let version = try? decoder.decode(Version.self, from: data) else {
            throw ProjectsFailure.malformed
        }
        guard version.schema_version == 1 else { throw ProjectsFailure.unsupportedVersion }
        guard let wire = try? decoder.decode(Wire.self, from: data) else { throw ProjectsFailure.malformed }
        var seen = Set<String>()
        let projects = wire.projects.filter { seen.insert($0.id).inserted }
        return ProjectsSnapshot(configured: wire.configured, roots: wire.roots, projects: projects)
    }

    func references(for project: Project) -> (shown: [DisplayReference], hidden: Int) {
        var shown: [DisplayReference] = []
        var hidden = 0
        var seen = Set<ProjectFileRef>()
        for ref in project.relatedFiles {
            guard seen.insert(ref).inserted, let root = roots.first(where: { $0.id == ref.root }),
                  let path = SafeRelativePath.normalize(ref.path) else {
                hidden += 1
                continue
            }
            shown.append(DisplayReference(rootID: root.id, rootName: root.label, kind: root.kind, path: path))
        }
        return (shown, hidden)
    }

    static func botLinks(ids: [String], bots: [Bot]) -> [BotLink] {
        ids.map { id in
            let bot = bots.first { $0.id == id }
            return BotLink(id: id, displayName: bot?.name ?? id, bot: (bot?.reachable ?? false) ? bot : nil)
        }
    }
    func botLinks(for project: Project, bots: [Bot]) -> [BotLink] { Self.botLinks(ids: project.botIds, bots: bots) }

    func projects(forBot id: String) -> [Project] { projects.filter { $0.botIds.contains(id) } }

    func filtered(_ query: String) -> [Project] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return projects }
        return projects.filter { p in
            ([p.title, p.summary ?? ""] + p.sources.flatMap { [$0.provider, $0.source] })
                .contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }
}

enum ProjectsLoadState: Equatable {
    case idle, loading, notConfigured, empty
    case loaded(ProjectsSnapshot)
    case failed(ProjectsFailure)

    init(snapshot: ProjectsSnapshot) {
        if !snapshot.configured { self = .notConfigured }
        else if snapshot.projects.isEmpty { self = .empty }
        else { self = .loaded(snapshot) }
    }
}

@MainActor @Observable
final class ProjectsModel {
    private(set) var state: ProjectsLoadState = .idle
    var query = ""
    @ObservationIgnored private let fetch: () async throws -> ProjectsSnapshot
    @ObservationIgnored private var generation = 0

    init(fetch: @escaping () async throws -> ProjectsSnapshot) { self.fetch = fetch }

    /// Loads (or reloads). The newest call wins; a cancelled call changes nothing but a spinner.
    func load() async {
        generation += 1
        let mine = generation
        let before = state
        if case .loaded = state {} else { state = .loading }
        do {
            let snapshot = try await fetch()
            guard mine == generation else { return }
            guard !Task.isCancelled else { return restore(before) }
            state = ProjectsLoadState(snapshot: snapshot)
        } catch {
            guard mine == generation else { return }
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return restore(before) }
            state = .failed(ProjectsFailure.classify(error))
        }
    }

    private func restore(_ before: ProjectsLoadState) {
        state = before == .loading ? .idle : before
    }

    func reset() {
        generation += 1
        state = .idle
        query = ""
    }
}
