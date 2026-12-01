import Foundation

/// Huge pastes (build 72): counts are stored and survive old saved drafts, a big paste is encoded and written off the
/// main thread with the newest edit winning, and the read-first sheet writes back once.
@main
struct BigPasteTests {
    static let server = URL(string: "https://bigpaste.tail0000.ts.net")!
    static let chat = ChatRef(profile: "main", sessionId: "big-paste")
    static let scope = "main|session/big-paste"

    @MainActor static func main() async throws {
        countsAreStoredAndDecodedFromOldDrafts()
        threshold()
        try await largeSaveRunsOffMainAndNewestWins()
        try await chatSavesBigPastesAndFlushWritesTheLatest()
        sheetWritesBackOnce()
        print("Verified big pastes: stored counts, old drafts decode, off-main saves keep the newest edit, one write-back")
    }

    static func big(_ lines: Int, tag: String = "") -> String {
        (0..<lines).map { "\(tag)\($0): 2026-11-29T14:24:50Z INFO bridge POST /m/chat/default/turn 200 in 41 ms" }
            .joined(separator: "\n") + "\n"
    }

    static func countsAreStoredAndDecodedFromOldDrafts() {
        let text = big(7_000)
        var p = PastedText(text: text)
        precondition(p.lines == 7_000, "lines: \(p.lines)")
        precondition(p.bytes == text.utf8.count && p.characters == text.count)
        precondition(p.sizeLabel == "7,000 lines" || p.sizeLabel == "7000 lines", p.sizeLabel)
        precondition(PastedText(text: "one line, no newline").lines == 1)
        precondition(PastedText(text: "").lines == 0)
        precondition(PastedText(text: String(repeating: "word ", count: 500)).sizeLabel.hasSuffix("characters"))
        // Editing re-counts once.
        p.text = "a\nb\nc"
        precondition(p.lines == 3 && p.characters == 5 && p.bytes == 5)

        // A draft saved by build 71 or older has no counts: it still decodes, and the counts are worked out.
        let id = UUID()
        let old = #"[{"id":"\#(id.uuidString)","text":"x\ny\n"},{"id":"\#(UUID().uuidString)","text":"q","quote":true,"answer":"a"}]"#
        let decoded = try! JSONDecoder().decode([PastedText].self, from: Data(old.utf8))
        precondition(decoded[0].id == id && decoded[0].lines == 2 && decoded[0].characters == 4 && decoded[0].bytes == 4)
        precondition(decoded[1].isQuote && decoded[1].answer == "a")
        // Counts round-trip, and stale counts (text changed elsewhere) are recomputed.
        let again = try! JSONDecoder().decode([PastedText].self, from: JSONEncoder().encode(decoded))
        precondition(again == decoded)
        let stale = #"[{"id":"\#(id.uuidString)","text":"abc","lines":40,"characters":9,"bytes":9}]"#
        let fixed = try! JSONDecoder().decode([PastedText].self, from: Data(stale.utf8))[0]
        precondition(fixed.lines == 1 && fixed.characters == 3 && fixed.bytes == 3)

        // Equality still means the same text (sizes only make it fail fast).
        let a = PastedText(id: id, text: "same"), b = PastedText(id: id, text: "same"), c = PastedText(id: id, text: "sane")
        precondition(a == b && a != c)
        // UIKit hands over bridged strings; the model keeps a native copy.
        let bridged = NSMutableString(string: big(50)) as String
        precondition(PastedText(text: bridged).text.utf8.withContiguousStorageIfAvailable { _ in true } == true)
    }

    static func threshold() {
        precondition(!PasteSplit.collapse(String(repeating: "a", count: 1_999)))
        precondition(PasteSplit.collapse(String(repeating: "a", count: 2_000)))
        precondition(PasteSplit.collapse(big(28_000)))
    }

    final class Seen: @unchecked Sendable {
        let lock = NSLock()
        var onMain = 0, encoded = 0
        func note() { lock.withLock { encoded += 1; if Thread.isMainThread { onMain += 1 } } }
    }

    @MainActor static func largeSaveRunsOffMainAndNewestWins() async throws {
        let disk = ComposerDisk.shared
        let account = ComposerDisk.key(for: server)
        disk.deleteAll(account)
        let seen = Seen()
        var errors = 0, callbacks = 0
        var last = ""
        let versions = (0..<20).map { [PastedText(text: big(2_000, tag: "v\($0)-"))] }
        let firstStarted = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        for (i, pastes) in versions.enumerated() {
            last = pastes[0].text
            // The first save is slow, so the later ones queue up behind it, as typing does behind a big write.
            disk.writeLater(part: .pastes, account: account, scope: scope, id: UUID(),
                            encode: {
                                seen.note()
                                if i == 0 {
                                    firstStarted.signal()
                                    releaseFirst.wait()
                                }
                                return try JSONEncoder().encode(pastes)
                            }) { error in
                callbacks += 1
                if error != nil { errors += 1 }
            }
            if i == 0 { precondition(firstStarted.wait(timeout: .now() + 10) == .success) }
        }
        releaseFirst.signal()
        disk.settleWrites()
        try await Task.sleep(for: .milliseconds(50))   // completions hop back to the main thread
        precondition(seen.onMain == 0, "a large paste was encoded on the main thread")
        precondition(seen.encoded == 2, "rapid saves were not coalesced: \(seen.encoded) encodes")
        precondition(errors == 0 && callbacks >= 1)
        let saved = try disk.read(account, scope: scope)
        precondition(saved.pastes.count == 1 && saved.pastes[0].text == last, "the newest edit did not win")
        // A main-thread save queued after it lands after it.
        try disk.write(nil, part: .pastes, account: account, scope: scope, id: UUID())
        let cleared = try disk.read(account, scope: scope)
        precondition(cleared.pastes.isEmpty)
        disk.deleteAll(account)
    }

    @MainActor static func chatSavesBigPastesAndFlushWritesTheLatest() async throws {
        let suite = "big-paste-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var credentials = [String: String]()
        let vault = SavedGateways(defaults: defaults, read: { credentials[$0] }, write: { credentials[$0] = $1; return true },
                                  remove: { credentials.removeValue(forKey: $0); return true })
        let disk = ComposerDisk.shared
        let account = ComposerDisk.key(for: server)
        disk.deleteAll(account)
        let host = AppModel(accounts: vault)
        try host.connect(GatewayLogin(server: server, token: "big-" + UUID().uuidString))
        let model = host.chat(for: chat)

        // A new big paste is saved at once (no flush): a crash a moment later still has it.
        model.absorbPaste(big(7_000))
        disk.settleWrites()
        let first = try disk.read(account, scope: scope)
        precondition(first.pastes.first?.lines == 7_000, "the new paste was not saved")

        // Rapid edits inside it wait for a pause; leaving the foreground (flushDraft) writes the newest.
        var newest = ""
        for i in 0..<10 {
            newest = big(7_000, tag: "edit\(i)-")
            model.pastedTexts[0].text = newest
        }
        precondition(!model.canEvictDraft, "a chat with an unsaved paste edit must not be evicted")
        model.flushDraft()
        precondition(model.canEvictDraft)
        let saved = try disk.read(account, scope: scope)
        precondition(saved.pastes.count == 1 && saved.pastes[0].text == newest, "flush did not write the newest edit")
        precondition(saved.pastes[0].lines == 7_000)

        // Without a flush, the pause writes it too.
        model.pastedTexts[0].text = big(300, tag: "paused-")   // still over the 8 KB line: the debounced path
        try await Task.sleep(for: .milliseconds(600))
        let paused = try disk.read(account, scope: scope)
        precondition(paused.pastes.first?.lines == 300, "the debounced save never ran")

        // Removing it is saved at once.
        model.removePastedText(model.pastedTexts[0].id)
        let removed = try disk.read(account, scope: scope)
        precondition(removed.pastes.isEmpty, "removing the paste was not saved")
        host.signOut()
        disk.deleteAll(account)
    }

    @MainActor static func sheetWritesBackOnce() {
        var reads = 0
        let untouched = PasteEdit()
        precondition(untouched.finish(current: { reads += 1; return "x" }) == nil, "an unedited sheet wrote back")
        precondition(reads == 0, "an unedited sheet read the whole text")

        let edited = PasteEdit()
        edited.noteEdit(); edited.noteEdit(); edited.noteEdit()
        precondition(edited.finish(current: { reads += 1; return "new text" }) == "new text")
        // Done, then the sheet's disappearance: still one write.
        precondition(edited.finish(current: { reads += 1; return "again" }) == nil)
        precondition(reads == 1)

        let removed = PasteEdit()
        removed.noteEdit()
        removed.discard()
        precondition(removed.finish(current: { "after remove" }) == nil, "a removed paste came back")
    }
}
