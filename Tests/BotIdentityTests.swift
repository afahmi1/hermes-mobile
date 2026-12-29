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
        func capability(feature: Bool, owner: String) throws -> Bool {
            let features = feature ? "[\"bot_identity_v1\"]" : "[]"
            let json = "{\"features\":\(features),\"device_id\":\"demo\",\"manage_devices\":false\(owner)}"
            return try JSONDecoder().decode(BridgeCapabilities.self, from: Data(json.utf8)).editsBotIdentity
        }
        let owner = try capability(feature: true, owner: ",\"can_edit_identity\":true")
        let guest = try capability(feature: true, owner: ",\"can_edit_identity\":false")
        let older = try capability(feature: true, owner: "")
        let noFeature = try capability(feature: false, owner: ",\"can_edit_identity\":true")
        check(owner && !guest && !older && !noFeature, "identity requires both the feature and the owner flag")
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

        let unavailable = IdentityFailure.from(status: 503, data: Data(#"{"code":"unavailable","error":"internal detail"}"#.utf8))
        check(unavailable == .unavailable && unavailable.message.contains("version of Hermes")
              && !unavailable.message.contains("internal detail"), "an incompatible Hermes version has its own safe message")
        check(IdentityFailure.from(status: 503, data: Data()) == .failed, "an unrelated 503 is not a version error")

        let duplicate = BotIdentityStore(bot: "sample") { _ in document }
        await duplicate.load()
        try await duplicate.perform(.add(.user, text: " abc "))
        check(duplicate.change?.kind == .alreadyThere && duplicate.change?.kind.offersUndo == false,
              "a duplicate 200 says already there without offering a new Undo")
        check(duplicate.document == document && document.user.usedAfterSaving(" abc ", replacing: nil) == document.user.used,
              "duplicate add changes neither revision nor character estimate")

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
        check(store.document == updated && store.change == nil, "conflict refreshes rows without marking a save")
        try await store.perform(.add(.user, text: "mine"))
        check(store.change?.section == .user && calls.last == .add(.user, text: "mine"), "keep mine can add without replacing another entry")
        let notice = store.change!.id
        store.clearChange(UUID())
        check(store.change?.id == notice, "an old timer cannot clear a newer notice")
        store.clearChange(notice)
        check(store.change == nil && store.document == updated, "clearing feedback does not change identity or history")
        do { try await store.perform(.undo(.user)) }
        catch { check(error as? IdentityFailure == .offline, "offline failure can be retried") }
        check(store.document == updated && !store.busy, "failure preserves document and unblocks retry")

        let wrongBot = BotIdentityStore(bot: "different") { _ in document }
        await wrongBot.load()
        check(wrongBot.document == nil && wrongBot.loadFailure == .malformed, "wrong-bot data never becomes visible")
        try checkDemo()
    }

    private static func checkDemo() throws {
        let server = DemoBotIdentity(longPersonality: true)
        func request(_ path: [String] = [], _ method: String = "GET", _ body: [String: Any] = [:],
                     bot: String = "default", conflict: Bool = false) -> (Int, [String: Any]) {
            server.respond(bot: bot, path: path, method: method, body: body, conflict: conflict)
        }
        func decode(_ value: [String: Any]) throws -> IdentityDocument {
            try JSONDecoder().decode(IdentityDocument.self, from: JSONSerialization.data(withJSONObject: value))
        }
        let atlas = try decode(request().1)
        let research = try decode(request(bot: "research").1)
        check(atlas.personality.used == 15_000 && !research.memory.enabled && research.memory.entries.isEmpty, "demo has long and disabled-empty fixtures")
        let duplicate = request(["user", "entries"], "POST", ["text": atlas.user.entries[0].text])
        let unchanged = try decode(duplicate.1)
        check(duplicate.0 == 200 && unchanged == atlas, "demo duplicate is a 200 with identical document and no Undo")
        let plain = atlas.personality.text + "\r\n\r\n## ملاحظات 🐦‍⬛\ne\u{301} "
        let payload = IdentityAction.personality(text: plain, revision: atlas.personality.revision).request(bot: "default").body!
        let saved = request(["personality"], "PUT", payload)
        let received = try decode(saved.1)
        check(saved.0 == 200 && received.personality.text.utf8.elementsEqual(plain.utf8),
              "long personality survives wire JSON byte for byte, including CRLF and decomposed Unicode")
        _ = request(["personality", "undo"], "POST")
        let add = try decode(request(["user", "entries"], "POST", ["text": "I sketch sunsets."]).1)
        let deleted = try decode(request(["user", "entries", add.user.entries.last!.id], "DELETE").1)
        let undone = try decode(request(["user", "undo"], "POST").1)
        let original = try decode(request(["user", "undo"], "POST").1)
        check(deleted.user == atlas.user && undone.user == add.user && original == atlas, "demo supports consecutive undo")
        let stillResearch = try decode(request(bot: "research").1)
        check(stillResearch == research && atlas.user != research.user, "demo writes are isolated by bot")
        let conflict = request(["user", "entries", atlas.user.entries[0].id], "PUT", ["text": "My draft"], conflict: true)
        check(conflict.0 == 409 && conflict.1["code"] as? String == "gone" && conflict.1["identity"] != nil, "demo can trigger an entry conflict")
        let tooLarge = request(["memory", "entries"], "POST", ["text": String(repeating: "a", count: 1400)])
        check(tooLarge.0 == 409 && tooLarge.1["code"] as? String == "over_limit" && tooLarge.1["over"] as? Int ?? 0 > 0, "demo sends authoritative overflow counts")
    }
}
