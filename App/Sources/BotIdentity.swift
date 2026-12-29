import Foundation
import Observation

enum IdentitySection: String, CaseIterable, Identifiable {
    case user, memory, personality
    var id: String { rawValue }
}

struct IdentityEntry: Codable, Identifiable, Equatable {
    let id: String
    let text: String
}

struct IdentityEntries: Codable, Equatable {
    var enabled: Bool
    var exists: Bool
    var revision: String
    var used: Int
    var limit: Int
    var externalProvider: String?
    var entries: [IdentityEntry]

    enum CodingKeys: String, CodingKey {
        case enabled, exists, revision, used, limit, entries
        case externalProvider = "external_provider"
    }

    func contains(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.contains { $0.text.utf8.elementsEqual(trimmed.utf8) }
    }

    func usedAfterSaving(_ text: String, replacing entry: IdentityEntry?) -> Int {
        if entry == nil, contains(text) { return used }
        let size = IdentityDocument.characters(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if let entry { return used - IdentityDocument.characters(entry.text) + size }
        guard !entries.isEmpty else { return size }
        // Hermes joins entries with a separator. Infer its width when there are enough entries to measure it.
        let width = entries.count > 1
            ? max(0, (used - entries.reduce(0) { $0 + IdentityDocument.characters($1.text) }) / (entries.count - 1))
            : 3   // newline, section sign, newline
        return used + width + size
    }
}

struct IdentityPersonality: Codable, Equatable {
    var exists: Bool
    var revision: String
    var text: String
    var used: Int
    var limit: Int
}

struct IdentityDocument: Codable, Equatable {
    let bot: String
    var user: IdentityEntries
    var memory: IdentityEntries
    var personality: IdentityPersonality
    var undo: [String: Bool]

    func entries(in section: IdentitySection) -> IdentityEntries? {
        switch section {
        case .user: user
        case .memory: memory
        case .personality: nil
        }
    }

    func canUndo(_ section: IdentitySection) -> Bool { undo[section.rawValue] == true }

    // Python len(str) counts Unicode code points, not Swift grapheme clusters or UTF-16 units.
    static func characters(_ text: String) -> Int { text.unicodeScalars.count }
}

enum IdentityAction: Equatable {
    case load
    case add(IdentitySection, text: String)
    case replace(IdentitySection, id: String, text: String)
    case delete(IdentitySection, id: String)
    case personality(text: String, revision: String)
    case undo(IdentitySection)

    func request(bot: String) -> (path: String, method: String, body: [String: String]?) {
        func esc(_ value: String) -> String {
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            if value == "." || value == ".." { return value.replacingOccurrences(of: ".", with: "%2E") }
            return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        }
        let base = "/m/manage/bots/\(esc(bot))/identity"
        switch self {
        case .load: return (base, "GET", nil)
        case let .add(section, text):
            return ("\(base)/\(section.rawValue)/entries", "POST", ["text": text])
        case let .replace(section, id, text):
            return ("\(base)/\(section.rawValue)/entries/\(esc(id))", "PUT", ["text": text])
        case let .delete(section, id):
            return ("\(base)/\(section.rawValue)/entries/\(esc(id))", "DELETE", nil)
        case let .personality(text, revision):
            return ("\(base)/personality", "PUT", ["text": text, "revision": revision])
        case let .undo(section): return ("\(base)/\(section.rawValue)/undo", "POST", [:])
        }
    }
}

enum IdentityFailure: Error, Equatable {
    case ownerRequired, notAllowed, notFound, blocked, empty, tooLong, nothingToUndo, unavailable
    case gone(IdentityDocument?), conflict(IdentityDocument?)
    case overLimit(used: Int?, limit: Int?, over: Int?)
    case signedOut, offline, failed, malformed, busy

    private struct Response: Decodable {
        var code: String?
        var used: Int?
        var limit: Int?
        var over: Int?
        var identity: IdentityDocument?
    }

    static func from(status: Int, data: Data) -> Self {
        let response = try? JSONDecoder().decode(Response.self, from: data)
        switch response?.code {
        case "owner_required": return .ownerRequired
        case "not_allowed", "read_only": return .notAllowed
        case "not_found": return .notFound
        case "unavailable": return .unavailable
        case "gone": return .gone(response?.identity)
        case "conflict": return .conflict(response?.identity)
        case "over_limit": return .overLimit(used: response?.used, limit: response?.limit, over: response?.over)
        case "blocked": return .blocked
        case "empty": return .empty
        case "too_long": return .tooLong
        case "nothing_to_undo": return .nothingToUndo
        case "failed": return .failed
        default:
            switch status {
            case 401: return .signedOut
            case 403: return .notAllowed
            case 404: return .notFound
            case 413: return .tooLong
            default: return .failed
            }
        }
    }

    var isConflict: Bool {
        switch self {
        case .gone, .conflict: true
        default: false
        }
    }

    var current: IdentityDocument? {
        switch self {
        case let .gone(document), let .conflict(document): document
        default: nil
        }
    }

    var message: String {
        switch self {
        case .ownerRequired: "Only the owner can edit this bot."
        case .notAllowed: "Identity editing is not available for this bot."
        case .notFound: "This bot is no longer available."
        case .unavailable: "This version of Hermes doesn’t support bot identity editing."
        case .blocked: "Hermes's safety check refused that text. Joined emoji, like a family, can cause this."
        case .empty: "Enter some text before saving."
        case .tooLong: "That text is too long. Shorten it and try again."
        case .nothingToUndo: "There's nothing left to undo."
        case .gone, .conflict: "The bot changed this while you were editing."
        case .overLimit: "There isn't enough room to save this text."
        case .signedOut: "Sign in again to edit this bot."
        case .offline: "Can't reach your Mac. Check your connection and try again."
        case .failed, .malformed: "Couldn't apply that change. Try again."
        case .busy: "A request is already in progress."
        }
    }
}

@MainActor @Observable
final class BotIdentityStore {
    let bot: String
    private let call: (IdentityAction) async throws -> IdentityDocument
    private(set) var document: IdentityDocument?
    private(set) var busy = false
    private(set) var loadFailure: IdentityFailure?
    enum ChangeKind {
        case saved, deleted, undone, alreadyThere

        var offersUndo: Bool { self == .saved || self == .deleted }

        var message: String {
            switch self {
            case .saved: "Changes saved"
            case .deleted: "Fact deleted"
            case .undone: "Change undone"
            case .alreadyThere: "This entry is already there"
            }
        }
    }

    struct Change {
        let id = UUID()
        let section: IdentitySection
        let kind: ChangeKind
    }

    private(set) var change: Change?

    func clearChange(_ id: UUID) {
        if change?.id == id { change = nil }
    }

    init(bot: String, call: @escaping (IdentityAction) async throws -> IdentityDocument) {
        self.bot = bot
        self.call = call
    }

    convenience init(bot: String) {
        self.init(bot: bot) { try await API.shared.botIdentity(bot: bot, action: $0) }
    }

    func load() async {
        guard !busy else { return }
        loadFailure = nil
        do { try await perform(.load) }
        catch is CancellationError {}
        catch let failure as IdentityFailure { loadFailure = failure }
        catch { loadFailure = .failed }
    }

    func perform(_ action: IdentityAction) async throws {
        guard !busy else { throw IdentityFailure.busy }
        busy = true
        defer { busy = false }
        let before = document
        do {
            let response = try await call(action)
            guard response.bot == bot else { throw IdentityFailure.malformed }
            document = response
            switch action {
            case .load: break
            case let .add(section, text):
                // A duplicate POST is successful but neither writes nor creates Undo history.
                let prior = before?.entries(in: section)
                let after = response.entries(in: section)
                let noWrite = prior?.revision == after?.revision && after?.contains(text) == true
                change = Change(section: section, kind: noWrite ? .alreadyThere : .saved)
            case let .replace(section, _, _):
                change = Change(section: section, kind: .saved)
            case let .delete(section, _):
                change = Change(section: section, kind: .deleted)
            case let .undo(section):
                change = Change(section: section, kind: .undone)
            case .personality:
                change = Change(section: .personality, kind: .saved)
            }
        } catch let failure as IdentityFailure {
            if let current = failure.current {
                guard current.bot == bot else { throw IdentityFailure.malformed }
                document = current
            }
            throw failure
        }
    }
}

extension API {
    func botIdentity(bot: String, action: IdentityAction) async throws -> IdentityDocument {
        let request = action.request(bot: bot)
        let status: Int, data: Data
        do { (status, data) = try await manageRaw(request.path, method: request.method, body: request.body) }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch is URLError { throw IdentityFailure.offline }
        catch APIError.notSignedIn { throw IdentityFailure.signedOut }
        catch { throw IdentityFailure.failed }
        guard (200..<300).contains(status) else { throw IdentityFailure.from(status: status, data: data) }
        guard let identity = try? JSONDecoder().decode(IdentityDocument.self, from: data) else { throw IdentityFailure.malformed }
        return identity
    }
}
