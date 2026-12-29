import CryptoKit
import Foundation

/// Sample mode only. Each demo process starts with two fictional profiles and independent undo stacks.
final class DemoBotIdentity: @unchecked Sendable {
    static let shared = DemoBotIdentity(longPersonality: {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "HMDemoLongPersonality")
        #else
        false
        #endif
    }())
    private static let separator = "\n§\n"
    private let lock = NSLock()
    private var documents: [String: IdentityDocument]
    private var history: [String: [IdentitySection: [DemoIdentityVersion]]] = [:]
    private var changedByBot: Set<String> = []

    init(longPersonality: Bool = false) {
        let atlas = "# Field Guide\n\nAsk one clear question if the goal is ambiguous. Start with the smallest useful step.\n\n## On the Trail\n\nWhen exploring a new trail, note where it starts and whether the loop closes. Say when a detail comes from an old map."
        let sections = (1...135).map { index in
            "\n\n### Field note \(index)\nDescribe the habitat first. Separate what you observed from what you inferred. Note what to check on the next visit."
        }.joined()
        documents = [
            "default": Self.fixture("default", user: [
                "I take my coffee black.",
                "I prefer trails with a loop rather than an out-and-back.",
                "Show metric distances first.",
                "My blue notebook is for field sketches, not to-do lists.",
                "I like recipes that can be cooked in one pan.",
                "Saturday mornings are for the farmers market.",
                "Remind me to bring binoculars when we plan a walk.",
                "Keep packing lists short enough to fit on an index card."
            ], memory: [
                "The marina loop starts behind the green gate.",
                "The field guide is on loan until Friday."
            ], personality: longPersonality ? String((atlas + sections).prefix(15_000)) : atlas, enabled: true),
            "research": Self.fixture("research", user: ["I keep pressed leaves in a red scrapbook."],
                                     memory: [], personality: "Read the whole field report before summarizing it.", enabled: false)
        ]
    }

    func respond(bot: String, path: [String], method: String, body: [String: Any], conflict: Bool = false) -> (Int, [String: Any]) {
        lock.withLock {
            guard var document = documents[bot] else { return error(403, "not_allowed") }
            if path.isEmpty && method == "GET" { return (200, json(document)) }
            guard let section = path.first.flatMap(IdentitySection.init(rawValue:)) else { return error(404, "not_found") }
            var stack = history[bot]?[section] ?? []
            let before = document
            if path.count == 2 && path[1] == "undo" && method == "POST" {
                guard let version = stack.last else { return error(409, "nothing_to_undo") }
                guard revision(document, section) == version.undoRevision else {
                    return error(409, "conflict", identity: document)
                }
                stack.removeLast()
                switch section {
                case .user: document.user = version.user
                case .memory: document.memory = version.memory
                case .personality: document.personality = version.personality
                }
            } else {
                let supplied = body["text"] as? String ?? ""
                if section == .personality {
                    guard path.count == 1 && method == "PUT" else { return error(404, "not_found") }
                    if conflict && changedByBot.insert(bot + ":personality").inserted {
                        Self.setPersonality("Start by confirming which map the hiker is using.", in: &document)
                        documents[bot] = document
                    }
                    guard body["revision"] as? String == document.personality.revision else {
                        return error(409, "conflict", identity: document)
                    }
                    guard !supplied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return error(400, "empty") }
                    let used = IdentityDocument.characters(supplied)
                    guard used <= document.personality.limit else { return over(used, document.personality.limit) }
                    Self.setPersonality(supplied, in: &document)
                } else {
                    guard let entries = document.entries(in: section), path.count >= 2, path[1] == "entries" else {
                        return error(404, "not_found")
                    }
                    let text = supplied.trimmingCharacters(in: .whitespacesAndNewlines)
                    var facts = entries.entries.map(\.text)
                    switch (method, path.count) {
                    case ("POST", 2):
                        guard !text.isEmpty else { return error(400, "empty") }
                        if entries.contains(text) { return (200, json(document)) }
                        facts.append(text)
                    case ("PUT", 3), ("DELETE", 3):
                        guard let index = entries.entries.firstIndex(where: { $0.id == path[2] }) else {
                            return error(409, "gone", identity: document)
                        }
                        if conflict && method == "PUT" && changedByBot.insert(bot + ":" + section.rawValue).inserted {
                            facts[index] = "I started taking my coffee with oat milk."
                            Self.setEntries(facts, section: section, in: &document)
                            documents[bot] = document
                            return error(409, "gone", identity: document)
                        }
                        if method == "DELETE" { facts.remove(at: index) }
                        else {
                            guard !text.isEmpty else { return error(400, "empty") }
                            facts[index] = text
                            var seen = Set<String>()
                            facts = facts.filter { seen.insert($0).inserted }
                        }
                    default: return error(404, "not_found")
                    }
                    let used = IdentityDocument.characters(facts.joined(separator: Self.separator))
                    guard used <= entries.limit else { return over(used, entries.limit) }
                    Self.setEntries(facts, section: section, in: &document)
                }
                if revision(document, section) != revision(before, section) {
                    stack.append(DemoIdentityVersion(document: before, undoRevision: revision(document, section)))
                    stack = Array(stack.suffix(20))
                }
            }
            history[bot, default: [:]][section] = stack
            document.undo[section.rawValue] = !stack.isEmpty
            documents[bot] = document
            return (200, json(document))
        }
    }

    private struct DemoIdentityVersion {
        let document: IdentityDocument
        let undoRevision: String
        var user: IdentityEntries { document.user }
        var memory: IdentityEntries { document.memory }
        var personality: IdentityPersonality { document.personality }
    }

    private func revision(_ document: IdentityDocument, _ section: IdentitySection) -> String {
        document.entries(in: section)?.revision ?? document.personality.revision
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func entrySet(_ texts: [String], enabled: Bool, exists: Bool = true, limit: Int) -> IdentityEntries {
        let joined = texts.joined(separator: separator)
        return .init(enabled: enabled, exists: exists, revision: digest(joined), used: IdentityDocument.characters(joined),
                     limit: limit, externalProvider: nil, entries: texts.map { .init(id: digest($0), text: $0) })
    }

    private static func fixture(_ bot: String, user: [String], memory: [String], personality: String, enabled: Bool) -> IdentityDocument {
        .init(bot: bot, user: entrySet(user, enabled: true, limit: 550),
              memory: entrySet(memory, enabled: enabled, exists: !memory.isEmpty, limit: 1300),
              personality: .init(exists: true, revision: digest(personality), text: personality,
                                 used: IdentityDocument.characters(personality), limit: 20_000),
              undo: Dictionary(uniqueKeysWithValues: IdentitySection.allCases.map { ($0.rawValue, false) }))
    }

    private static func setPersonality(_ text: String, in document: inout IdentityDocument) {
        document.personality = .init(exists: true, revision: digest(text), text: text,
                                     used: IdentityDocument.characters(text), limit: document.personality.limit)
    }

    private static func setEntries(_ texts: [String], section: IdentitySection, in document: inout IdentityDocument) {
        guard let before = document.entries(in: section) else { return }
        let next = entrySet(texts, enabled: before.enabled, limit: before.limit)
        if section == .user { document.user = next } else { document.memory = next }
    }

    private func json(_ document: IdentityDocument) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(document),
              var body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        for key in ["user", "memory"] {
            if var section = body[key] as? [String: Any] {
                section["external_provider"] = NSNull()
                body[key] = section
            }
        }
        return body
    }

    private func error(_ status: Int, _ code: String, identity: IdentityDocument? = nil) -> (Int, [String: Any]) {
        var body: [String: Any] = ["code": code, "error": "The sample couldn't apply that change."]
        if let identity { body["identity"] = json(identity) }
        return (status, body)
    }

    private func over(_ used: Int, _ limit: Int) -> (Int, [String: Any]) {
        (409, ["code": "over_limit", "error": "That text doesn't fit.", "used": used, "limit": limit, "over": used - limit])
    }
}
