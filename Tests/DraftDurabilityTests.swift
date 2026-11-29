import Foundation
import SQLite3

/// Unsent drafts must survive every change of login: folders older builds keyed by a token are adopted by the
/// gateway they belong to, an orphan under a forgotten token is never dropped, a save that failed is written later,
/// and the Mac's backup copy follows the rules in DraftMirror.
@main
struct DraftDurabilityTests {
    static let server = URL(string: "https://durable.tail0000.ts.net")!
    static let otherServer = URL(string: "https://other-mac.tail0000.ts.net")!
    static let chat = ChatRef(profile: "main", sessionId: "long-message")
    static let scope = "main|session/long-message"

    @MainActor static func vault() -> (SavedGateways, () -> Void) {
        let suite = "draft-durability-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        var credentials = [String: String]()
        let vault = SavedGateways(defaults: defaults, read: { credentials[$0] },
                                  write: { credentials[$0] = $1; return true },
                                  remove: { credentials.removeValue(forKey: $0); return true })
        return (vault, { defaults.removePersistentDomain(forName: suite) })
    }

    @MainActor static func main() async throws {
        let disk = ComposerDisk.shared
        // Start from an empty drafts folder: adoption scans every folder on the "phone".
        try? FileManager.default.removeItem(at: disk.root)
        let gateway = ComposerDisk.key(for: server)
        precondition(gateway == ComposerDisk.key(for: URL(string: "https://DURABLE.tail0000.ts.net:443/")!),
                     "the draft key must not depend on how the address is spelled")
        precondition(!gateway.contains("tok"))

        try await signOutAndRepairKeepTheDraft(disk, gateway)
        try await oldTokenFolderIsMigrated(disk, gateway)
        try await orphanUnderAnotherTokenIsAdopted(disk, gateway)
        try await orphanWithSeveralGatewaysIsOfferedNotLost(disk, gateway)
        try await conflictingDraftsAreBothKept(disk, gateway)
        try await failedWriteIsRetried(disk, gateway)
        try await folderRecordsItsGateway(disk, gateway)
        try await macBackupFollowsTheRules()
        try await replacingADraftKeepsItRecoverable(disk, gateway)
        print("Verified drafts survive sign-out, re-pairing, old token folders, orphans, conflicts, failed saves and the Mac backup")
    }

    /// The reported bug: a long draft, sign out for a gateway update, sign back in (a new token): the draft is there.
    @MainActor static func signOutAndRepairKeepTheDraft(_ disk: ComposerDisk, _ gateway: String) async throws {
        let (vault, done) = vault()
        defer { done() }
        let host = AppModel(accounts: vault)
        try host.connect(GatewayLogin(server: server, token: "first-" + UUID().uuidString))
        let long = String(repeating: "a long message I was still writing. ", count: 400)   // over 8 KB: the debounced path
        host.chat(for: chat).draft = long
        // No flush: signing out itself must write a draft still waiting on its typing pause.
        host.signOut()
        precondition(!host.signedIn)
        let afterSignOut = try disk.read(gateway, scope: scope)
        precondition(afterSignOut.text == long, "sign-out lost the debounced draft")
        try host.connect(GatewayLogin(server: server, token: "second-" + UUID().uuidString))
        precondition(host.chat(for: chat).draft == long, "a new token did not find the draft")
        // Removing the gateway from the phone keeps it too.
        try host.connect(GatewayLogin(server: otherServer, token: UUID().uuidString))
        await host.forgetGateway(server)
        let afterForget = try disk.read(gateway, scope: scope)
        precondition(afterForget.text == long, "forgetting the gateway deleted its draft")
        disk.deleteAll(gateway)
        disk.deleteAll(ComposerDisk.key(for: otherServer))
        host.signOut()
    }

    /// An older build's folder, keyed by SHA256(server|token), for a sign-in still saved on the phone.
    @MainActor static func oldTokenFolderIsMigrated(_ disk: ComposerDisk, _ gateway: String) async throws {
        let (vault, done) = vault()
        defer { done() }
        let login = GatewayLogin(server: server, token: "saved-" + UUID().uuidString)
        precondition(vault.remember(login))
        let legacy = API.accountID(for: login)
        try disk.write(Data("from build 68".utf8), part: .text, account: legacy, scope: scope, id: UUID())
        try disk.write(try JSONEncoder().encode([PastedText(text: "a pasted log")]), part: .pastes, account: legacy, scope: scope, id: UUID())
        let host = AppModel(accounts: vault)
        try host.connect(login)
        let migrated = host.chat(for: chat)
        precondition(migrated.draft == "from build 68" && migrated.pastedTexts.map(\.text) == ["a pasted log"], "old folder not migrated")
        precondition(!FileManager.default.fileExists(atPath: disk.root.appendingPathComponent(legacy).path), "old folder left behind")
        disk.deleteAll(gateway)
        host.signOut()
    }

    /// The token that made a folder is gone (re-paired long ago), and this phone knows one gateway: adopt it.
    @MainActor static func orphanUnderAnotherTokenIsAdopted(_ disk: ComposerDisk, _ gateway: String) async throws {
        let (vault, done) = vault()
        defer { done() }
        let forgotten = API.accountID(for: GatewayLogin(server: server, token: "revoked-" + UUID().uuidString))
        try disk.write(Data("written under a token nobody remembers".utf8), part: .text, account: forgotten, scope: scope, id: UUID())
        let host = AppModel(accounts: vault)
        try host.connect(GatewayLogin(server: server, token: "current-" + UUID().uuidString))
        precondition(host.chat(for: chat).draft == "written under a token nobody remembers", "orphan not adopted")
        precondition(host.recoverableDrafts.isEmpty)
        precondition(!FileManager.default.fileExists(atPath: disk.root.appendingPathComponent(forgotten).path))
        disk.deleteAll(gateway)
        host.signOut()
    }

    /// Several gateways saved: an orphan can't be placed by itself. It is offered in Settings, never deleted.
    @MainActor static func orphanWithSeveralGatewaysIsOfferedNotLost(_ disk: ComposerDisk, _ gateway: String) async throws {
        let (vault, done) = vault()
        defer { done() }
        precondition(vault.remember(GatewayLogin(server: otherServer, token: UUID().uuidString)))
        let forgotten = API.accountID(for: GatewayLogin(server: server, token: "lost-" + UUID().uuidString))
        try disk.write(Data("which Mac was this for?".utf8), part: .text, account: forgotten, scope: scope, id: UUID())
        let host = AppModel(accounts: vault)
        try host.connect(GatewayLogin(server: server, token: UUID().uuidString))
        precondition(host.chat(for: chat).draft.isEmpty)
        precondition(host.recoverableDrafts.map(\.id) == [forgotten] && host.recoverableDrafts[0].drafts == 1
                     && host.recoverableDrafts[0].preview == "which Mac was this for?", "orphan not offered")
        // Still offered after another launch and sign-in.
        host.signOut()
        try host.connect(GatewayLogin(server: server, token: UUID().uuidString))
        precondition(host.recoverableDrafts.map(\.id) == [forgotten])
        host.adoptRecoverableDrafts(forgotten)
        precondition(host.recoverableDrafts.isEmpty && host.chat(for: chat).draft == "which Mac was this for?")
        disk.deleteAll(gateway)
        disk.deleteAll(ComposerDisk.key(for: otherServer))
        host.signOut()
    }

    /// Two copies of one chat's draft: the newer stays in the box, the other is kept as a pasted chunk.
    @MainActor static func conflictingDraftsAreBothKept(_ disk: ComposerDisk, _ gateway: String) async throws {
        let (vault, done) = vault()
        defer { done() }
        let host = AppModel(accounts: vault)
        try host.connect(GatewayLogin(server: server, token: UUID().uuidString))
        host.chat(for: chat).draft = "older words in the new folder"
        let image = SendAttachment(mime: "image/jpeg", filename: "a.jpg", base64: "YWJj")
        host.signOut()
        try await Task.sleep(for: .milliseconds(1100))   // file dates have one-second resolution
        let legacy = API.accountID(for: GatewayLogin(server: server, token: "old-" + UUID().uuidString))
        try disk.write(Data("newer words in an old folder".utf8), part: .text, account: legacy, scope: scope, id: UUID())
        try disk.write(try JSONEncoder().encode([image]), part: .media, account: legacy, scope: scope, id: UUID())
        try host.connect(GatewayLogin(server: server, token: UUID().uuidString))
        let merged = host.chat(for: chat)
        precondition(merged.draft == "newer words in an old folder", "the newer draft is not in the box: \(merged.draft)")
        precondition(merged.pastedTexts.map(\.text) == ["older words in the new folder"], "the other draft was dropped")
        precondition(merged.draftAttachments == [image])
        disk.deleteAll(gateway)
        host.signOut()
    }

    /// A save the disk refused stays in memory and is written by the next retry, even after the chat is gone.
    @MainActor static func failedWriteIsRetried(_ disk: ComposerDisk, _ gateway: String) async throws {
        let (vault, done) = vault()
        defer { done() }
        let host = AppModel(accounts: vault)
        disk.deleteAll(gateway)
        let blocker = disk.root.appendingPathComponent(gateway)
        try FileManager.default.createDirectory(at: disk.root, withIntermediateDirectories: true)
        try Data().write(to: blocker)   // a file where the folder must go: every save fails
        try host.connect(GatewayLogin(server: server, token: UUID().uuidString))
        let c = host.chat(for: chat)
        c.draft = "typed while storage was unavailable"
        precondition(c.error != nil && !c.canEvictDraft && disk.hasUnsaved)
        // The person signs out before storage comes back: the edit must not die with the chat.
        host.signOut()
        precondition(disk.hasUnsaved)
        try FileManager.default.removeItem(at: blocker)
        host.retryDraftStorage()   // what foreground and protected-data-available run
        let retried = try disk.read(gateway, scope: scope)
        precondition(!disk.hasUnsaved && retried.text == "typed while storage was unavailable", "failed save never written")
        try host.connect(GatewayLogin(server: server, token: UUID().uuidString))
        precondition(host.chat(for: chat).draft == "typed while storage was unavailable")
        disk.deleteAll(gateway)
        host.signOut()
    }

    /// Each folder records its gateway, so it can always be matched whatever token wrote it.
    @MainActor static func folderRecordsItsGateway(_ disk: ComposerDisk, _ gateway: String) async throws {
        let (vault, done) = vault()
        defer { done() }
        let host = AppModel(accounts: vault)
        try host.connect(GatewayLogin(server: server, token: UUID().uuidString))
        host.chat(for: chat).draft = "x"
        host.signOut()
        var db: OpaquePointer?
        precondition(sqlite3_open_v2(disk.root.appendingPathComponent(gateway).appendingPathComponent("drafts.sqlite").path,
                                     &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        precondition(sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key='server'", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        precondition(sqlite3_step(stmt) == SQLITE_ROW && String(cString: sqlite3_column_text(stmt, 0)) == server.absoluteString)
        // A folder from the same Mac under an old address joins once the bridge's id is known.
        let renamed = URL(string: "https://old-name.tail0000.ts.net")!
        let oldKey = ComposerDisk.key(for: renamed)
        _ = disk.key(for: renamed)
        disk.noteBridge("b" + String(repeating: "0", count: 31), for: oldKey)
        try disk.write(Data("drafted before the Mac was renamed".utf8), part: .text, account: oldKey, scope: "main|new", id: UUID())
        try host.connect(GatewayLogin(server: server, token: UUID().uuidString))
        let before = try disk.read(gateway, scope: "main|new")
        precondition(before.text.isEmpty)
        disk.noteBridge("b" + String(repeating: "0", count: 31), for: gateway)
        host.adoptDrafts()
        let after = try disk.read(gateway, scope: "main|new")
        precondition(after.text == "drafted before the Mac was renamed", "same bridge not adopted")
        disk.deleteAll(gateway)
        host.signOut()
    }

    /// Edit as New Message or a picked command replaces the message box: the old draft must come back with Undo.
    @MainActor static func replacingADraftKeepsItRecoverable(_ disk: ComposerDisk, _ gateway: String) async throws {
        let (vault, done) = vault()
        defer { done() }
        let host = AppModel(accounts: vault)
        try host.connect(GatewayLogin(server: server, token: UUID().uuidString))
        let c = host.chat(for: chat)
        c.draft = "three paragraphs I have not sent"
        c.replaceDraft(with: "edit of an old message")
        precondition(c.draft == "edit of an old message" && c.replacedDraft?.text == "three paragraphs I have not sent")
        c.undoReplace()
        precondition(c.draft == "three paragraphs I have not sent", "undo did not bring the draft back")
        precondition(c.pastedTexts.map(\.text) == ["edit of an old message"], "undo dropped the replacement")
        let saved = try disk.read(gateway, scope: scope)
        precondition(saved.text == "three paragraphs I have not sent", "the restored draft was not saved")
        // Editing a sent reply to several messages replaces the box and the pills: also recoverable.
        c.pastedTexts = []
        c.draft = "words for the next reply"
        precondition(c.restoreReplies(from: "> first quote\n\nanswer one\n\n> second quote\n\nanswer two"))
        precondition(c.replacedDraft?.text == "words for the next reply")
        c.undoReplace()
        precondition(c.draft == "words for the next reply")
        // An empty box has nothing to keep.
        c.draft = ""
        c.pastedTexts = []
        c.replaceDraft(with: "/help ")
        precondition(c.replacedDraft == nil)
        disk.deleteAll(gateway)
        host.signOut()
    }

    /// The Mac's copy: pushed after a pause, kept while a send is unconfirmed, deleted only when the composer is
    /// empty and nothing is pending, retried after a network failure, restored into an empty composer.
    @MainActor static func macBackupFollowsTheRules() async throws {
        final class FakeMac {
            var drafts: [String: DraftMirror.Draft] = [:]
            var reachable = true
            var puts = 0
        }
        let mac = FakeMac()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let transport = DraftMirror.Transport(
            put: { _, scope, d in guard mac.reachable else { throw URLError(.notConnectedToInternet) }; mac.puts += 1; mac.drafts[scope] = d },
            get: { _, scope in guard mac.reachable else { throw URLError(.notConnectedToInternet) }; return mac.drafts[scope] },
            delete: { _, scope, before in
                guard mac.reachable else { throw URLError(.notConnectedToInternet) }
                if let d = mac.drafts[scope], d.edited <= before { mac.drafts.removeValue(forKey: scope) }
            },
            supported: { _ in true })
        let mirror = DraftMirror(file: file, transport: transport)
        mirror.delay = .milliseconds(50)
        // Typing: one push after the pause, not one per keystroke.
        for word in ["a", "ab", "abc"] { mirror.save(server: server, scope: scope, text: word, pastes: [], attachments: []) }
        try await Task.sleep(for: .milliseconds(200))
        await mirror.settle()
        precondition(mac.puts == 1 && mac.drafts[scope]?.text == "abc")
        // Offline: the change waits on disk and goes out on the next flush.
        mac.reachable = false
        mirror.save(server: server, scope: scope, text: "written offline", pastes: [], attachments: [])
        try await Task.sleep(for: .milliseconds(150))
        await mirror.settle()
        precondition(mirror.isPending(server: server, scope: scope) && FileManager.default.fileExists(atPath: file.path))
        let reopened = DraftMirror(file: file, transport: transport)   // the app was killed meanwhile
        mac.reachable = true
        reopened.flushAll()
        await reopened.settle()
        precondition(mac.drafts[scope]?.text == "written offline" && !reopened.isPending(server: server, scope: scope))
        // Discarding the draft removes the Mac's copy.
        reopened.clear(server: server, scope: scope)
        await reopened.settle()
        precondition(mac.drafts[scope] == nil)
        // Restore: an empty composer gets the Mac's copy back; nothing is fetched over a pending local change.
        mac.drafts[scope] = DraftMirror.Draft(text: "from the old phone", pastes: [], attachments: [], edited: 1)
        let restored = await reopened.fetch(server: server, scope: scope)
        precondition(restored?.text == "from the old phone")
        reopened.save(server: server, scope: scope, text: "local", pastes: [], attachments: [])
        let shadowed = await reopened.fetch(server: server, scope: scope)
        precondition(shadowed == nil, "fetched over a pending local change")
        await reopened.settle()
        // A bridge without backups: nothing waits forever.
        let old = DraftMirror(file: file, transport: DraftMirror.Transport(put: transport.put, get: transport.get,
                                                                           delete: transport.delete, supported: { _ in false }))
        old.save(server: server, scope: "x", text: "y", pastes: [], attachments: [])
        old.flushAll()
        await old.settle()
        precondition(!old.isPending(server: server, scope: "x"))
    }
}
