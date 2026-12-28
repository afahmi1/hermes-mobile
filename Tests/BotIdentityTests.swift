import Foundation

private func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    precondition(condition(), name)
    print("PASS: \(name)")
}

@main
struct BotIdentityTests {
    @MainActor static func main() async throws {
        let json = #"""
        {"bot":"sample","user":{"enabled":false,"exists":true,"revision":"ab","used":7,"limit":10,"external_provider":"sample-only","entries":[{"id":"a1","text":"é"},{"id":"b2","text":"abc"}]},"memory":{"enabled":true,"exists":false,"revision":"cd","used":0,"limit":20,"external_provider":null,"entries":[]},"personality":{"exists":true,"revision":"ef","text":"Sample","used":6,"limit":20000},"undo":{"user":false,"memory":true,"personality":false}}
        """#
        let document = try JSONDecoder().decode(IdentityDocument.self, from: Data(json.utf8))
        check(document.bot == "sample" && !document.user.enabled && document.user.externalProvider == "sample-only", "owner document decodes with disabled store")
        check(document.canUndo(.memory) && !document.canUndo(.user) && !document.memory.exists, "undo flags and missing file stay distinct")
        check(IdentityDocument.characters("e\u{301}🐦") == 3, "count Python code points, not graphemes or UTF-16")
        check(document.user.usedAfterSaving(" x ", replacing: document.user.entries.last) == 5, "estimate replacing a longer entry")
        check(document.user.usedAfterSaving("xy", replacing: nil) == 12 && document.memory.usedAfterSaving("xy", replacing: nil) == 2, "estimate adding including separator only when needed")

        let put = IdentityAction.replace(.memory, id: "a/b", text: "draft").request(bot: "unit/test")
        check(put.method == "PUT" && put.path == "/m/manage/bots/unit%2Ftest/identity/memory/entries/a%2Fb" && put.body == ["text": "draft"], "entry write uses escaped path segments")
        let personality = IdentityAction.personality(text: "draft", revision: "ef").request(bot: "sample")
        check(personality.body == ["text": "draft", "revision": "ef"] && personality.path.hasSuffix("/identity/personality"), "personality sends edit's starting revision")
        check(IdentityAction.undo(.user).request(bot: "sample").method == "POST" && IdentityAction.delete(.user, id: "a").request(bot: "sample").body == nil, "undo and delete match the contract")

        let gone = IdentityFailure.from(status: 409, data: Data("{\"code\":\"gone\",\"identity\":\(json)}".utf8))
        check(gone == .gone(document) && gone.isConflict, "gone carries the fresh document")
        let limit = IdentityFailure.from(status: 409, data: Data(#"{"error":"ignore server text","code":"over_limit","used":21,"limit":20,"over":1}"#.utf8))
        check(limit == .overLimit(used: 21, limit: 20, over: 1) && !limit.message.contains("ignore"), "limit counts map; arbitrary response text is not surfaced")
        check(IdentityFailure.from(status: 403, data: Data(#"{"code":"owner_required"}"#.utf8)) == .ownerRequired, "owner-only failure maps")

        var updated = document
        updated.user.entries.removeLast()
        var calls: [IdentityAction] = []
        let store = BotIdentityStore(bot: "sample") { action in
            calls.append(action)
            switch action {
            case .load: return document
            case .replace: throw IdentityFailure.gone(updated)
            case .add: return updated
            default: throw IdentityFailure.offline
            }
        }
        await store.load()
        check(store.document == document && store.loadFailure == nil, "injected load publishes document")
        do { try await store.perform(.replace(.user, id: "b2", text: "mine")) }
        catch { check(error as? IdentityFailure == .gone(updated), "store forwards conflict to editor") }
        check(store.document == updated && store.lastChangedSection == nil, "conflict refreshes rows without marking a save")
        try await store.perform(.add(.user, text: "mine"))
        check(store.lastChangedSection == .user && calls.last == .add(.user, text: "mine"), "keep mine can add without replacing another entry")
        do { try await store.perform(.undo(.user)) }
        catch { check(error as? IdentityFailure == .offline, "offline failure can be retried") }
        check(store.document == updated && !store.busy, "failure preserves document and unblocks retry")

        let wrongBot = BotIdentityStore(bot: "different") { _ in document }
        await wrongBot.load()
        check(wrongBot.document == nil && wrongBot.loadFailure == .malformed, "wrong-bot data never becomes visible")
    }
}
