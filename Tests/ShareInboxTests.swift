import Foundation

/// The Share extension hand-off: a share is invisible until committed, taken oldest first for its own gateway only,
/// kept when it can't be delivered, deleted once in the outbox, retried under the same message ids after a crash,
/// and big ones split into messages Hermes can take. The directory keeps other saved gateways' chats.
@main
struct ShareInboxTests {
    static var failures = 0
    static func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
        if !ok() { failures += 1; print("FAIL line \(line): \(what)") }
    }

    static func item(_ name: String, _ mime: String, size: Int = 3) -> ShareManifest.Item {
        ShareManifest.Item(file: name, mime: mime, size: size, kind: mime.hasPrefix("image/") ? "photo" : "file")
    }

    /// A staged share with real files, committed or not.
    static func stage(_ store: ShareStore, server: String, target: ShareTarget, text: String = "look",
                      files: [(String, String)], created: Date = Date(), commit: Bool = true) throws -> ShareManifest {
        let (id, folder, dir) = try store.begin()
        var items: [ShareManifest.Item] = []
        for (name, mime) in files {
            try Data("bytes of \(name)".utf8).write(to: dir.appendingPathComponent(name))
            items.append(ShareManifest.Item(file: name, mime: mime, size: 9 + name.utf8.count, kind: "file"))
        }
        let manifest = ShareManifest(id: id, created: created, server: server, serverName: nil, target: target, text: text, items: items)
        if commit { try store.commit(manifest, staging: folder) }
        return manifest
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("share-inbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ShareStore(root: root)
        let mac = "https://frostbyte.tail0f4208.ts.net"
        let other = "https://mothership.tail0f4208.ts.net"
        let chat = ShareTarget(profile: "default", session: "20261129_1", title: "Plate B")

        // Nothing there yet: nothing to take, and a missing directory reads as "signed out".
        check(store.pending().isEmpty, "empty store has no shares")
        check(store.readDirectory() == nil, "no directory before the app writes one")

        // A share mid-copy (extension still running or killed) is never taken.
        let half = try stage(store, server: mac, target: chat, files: [("a.heic", "image/heic")], commit: false)
        check(store.pending().isEmpty, "uncommitted share is invisible")
        var calls = 0
        await store.drain(server: mac) { _, _ in calls += 1; return .delivered }
        check(calls == 0, "drain skips staging folders")
        // Left behind for an hour: swept. A fresh one stays.
        let stagingFolder = store.shares.appendingPathComponent(ShareStore.incomingPrefix + half.id.uuidString)
        store.sweep(now: Date())
        check(FileManager.default.fileExists(atPath: stagingFolder.path), "fresh staging folder survives a sweep")
        store.sweep(now: Date().addingTimeInterval(7200))
        check(!FileManager.default.fileExists(atPath: stagingFolder.path), "abandoned staging folder is swept")

        // A manifest naming a file that isn't there is refused, not committed.
        do {
            let (id, folder, _) = try store.begin()
            let bad = ShareManifest(id: id, created: Date(), server: mac, serverName: nil, target: chat, text: "", items: [item("gone.pdf", "application/pdf")])
            var threw = false
            do { try store.commit(bad, staging: folder) } catch { threw = true }
            check(threw, "commit refuses a missing file")
            check(store.pending().isEmpty, "refused share not visible")
            store.abandon(folder)
        }
        // A manifest whose file name tries to leave its folder is refused too.
        do {
            let (id, folder, _) = try store.begin()
            let bad = ShareManifest(id: id, created: Date(), server: mac, serverName: nil, target: chat, text: "", items: [item("../../directory.json", "application/json")])
            var threw = false
            do { try store.commit(bad, staging: folder) } catch { threw = true }
            check(threw, "commit refuses a path outside the share")
            store.abandon(folder)
        }

        // Committed shares: oldest first, round-trip exactly, files where the manifest says.
        let older = try stage(store, server: mac, target: chat, text: "first", files: [("IMG_0001.HEIC", "image/heic")], created: Date().addingTimeInterval(-60))
        let newer = try stage(store, server: mac, target: ShareTarget(profile: "coder", session: nil, title: "New chat with Coder"),
                              text: "second", files: [("talk.m4a", "audio/mp4"), ("clip.mov", "video/quicktime")], created: Date().addingTimeInterval(-30))
        let elsewhere = try stage(store, server: other, target: chat, text: "for the other Mac", files: [("x.pdf", "application/pdf")])
        let listed = store.pending()
        check(listed.map(\.manifest.id) == [older.id, newer.id, elsewhere.id], "oldest first")
        check(listed.first?.manifest == older, "manifest round-trips")
        if let first = listed.first {
            let file = store.files(of: first.folder).appendingPathComponent("IMG_0001.HEIC")
            check((try? String(contentsOf: file, encoding: .utf8)) == "bytes of IMG_0001.HEIC", "HEIC kept byte for byte, still HEIC")
        }

        // Signed out: nothing is taken. Another gateway's share waits for that gateway.
        let none = await store.drain(server: nil) { _, _ in .delivered }
        check(none.isEmpty && store.pending().count == 3, "signed out takes nothing")

        // Offline / the chat can't take it now: kept, untouched.
        var seen: [UUID] = []
        await store.drain(server: mac) { m, _ in seen.append(m.id); return .keep }
        check(seen == [older.id, newer.id], "only this gateway's shares, in order")
        check(store.pending().count == 3, "kept shares stay")

        // A new chat was created but queueing failed: the share now points at that chat for every retry.
        await store.drain(server: mac) { m, _ in
            m.id == newer.id ? .retarget(ShareTarget(profile: "coder", session: "20261129_9", title: "New chat with Coder")) : .keep
        }
        check(store.pending().first { $0.manifest.id == newer.id }?.manifest.target.session == "20261129_9", "retarget is written down")

        // Delivered: folder gone, the other gateway's still waits.
        let done = await store.drain(server: mac) { _, files in
            FileManager.default.fileExists(atPath: files.path) ? .delivered : .keep
        }
        check(done == [older.id, newer.id], "both delivered")
        check(store.pending().map(\.manifest.id) == [elsewhere.id], "other gateway's share still waiting")
        check((try? FileManager.default.contentsOfDirectory(atPath: store.shares.path))?.count == 1, "delivered folders deleted")

        // Killed after the outbox write but before the delete: the retry gets the same message ids, so the outbox
        // (and the bridge) see a repeat of the same message, never a second one.
        check(SharedInbox.messageID(older.id, 0) == older.id, "first message uses the share id")
        check(SharedInbox.messageID(older.id, 1) == SharedInbox.messageID(older.id, 1), "later ids are stable")
        check(SharedInbox.messageID(older.id, 1) != SharedInbox.messageID(older.id, 2), "later ids differ per message")
        check(SharedInbox.messageID(older.id, 1) != SharedInbox.messageID(newer.id, 1), "ids differ per share")
        check(SharedInbox.messageID(older.id, 3).uuidString.dropFirst(14).first == "5", "derived ids are well-formed v5 UUIDs")

        // Duplicate share: same chat, words and files within ten minutes asks first; a different chat doesn't.
        let again = ShareManifest(id: UUID(), created: Date(), server: elsewhere.server, serverName: nil, target: elsewhere.target,
                                  text: elsewhere.text, items: elsewhere.items)
        check(store.duplicate(of: again) != nil, "same thing to the same chat is a duplicate")
        check(store.duplicate(of: again, now: Date().addingTimeInterval(1200)) == nil, "not after the window")
        var moved = again
        moved.target = ShareTarget(profile: "default", session: "other", title: nil)
        check(store.duplicate(of: moved) == nil, "another chat is not a duplicate")
        var reworded = again
        reworded.text = "something else"
        check(store.duplicate(of: reworded) == nil, "other words are not a duplicate")

        // Splitting: photos in even groups Hermes looks at whole, other files ride with the first message.
        let photos = (0..<25).map { item("p\($0).heic", "image/heic") }
        let docs = [item("a.pdf", "application/pdf"), item("b.mov", "video/quicktime")]
        let plan = SharedInbox.plan(photos + docs, images: 10)
        check(plan.map(\.count) == [11, 8, 8] || plan.map(\.count) == [9 + 2, 8, 8], "25 photos at 10 go 9 + 8 + 8, files with the first: \(plan.map(\.count))")
        check(Set(plan.flatMap { $0 }) == Set(0..<27) && plan.flatMap { $0 }.count == 27, "every item exactly once")
        check(plan.allSatisfy { g in g.filter { $0 < 25 }.count <= 10 }, "never over Hermes's photo limit")
        let manyFiles = (0..<45).map { item("f\($0).txt", "text/plain") }
        let filesPlan = SharedInbox.plan(manyFiles, images: 10)
        check(filesPlan.map(\.count) == [20, 20, 5], "files split at 20 a message: \(filesPlan.map(\.count))")
        check(SharedInbox.plan([], images: 10).isEmpty, "text-only share has no file groups")
        check(SharedInbox.plan(docs, images: 10) == [[0, 1]], "a few files are one message")
        check(SharedInbox.words("hi", message: 0, of: 1) == "hi", "one message keeps the words as they are")
        check(SharedInbox.words("hi", message: 0, of: 3).hasPrefix("hi\n\n(Shared in 3 messages."), "first of several says so")
        check(SharedInbox.words("hi", message: 2, of: 3) == "Part 3 of 3 of what I shared, continuing my earlier message.", "later parts")

        // Names: kept readable, never a path, never hidden.
        check(SharedInbox.safeName("../../etc/passwd") == "etcpasswd" || !SharedInbox.safeName("../../etc/passwd").contains("/"), "no separators")
        check(!SharedInbox.safeName(".hidden").hasPrefix("."), "no hidden names")
        check(SharedInbox.safeName("") == "File", "empty gets a name")
        check(SharedInbox.safeName("Screenshot 2026-11-29 at 9.41.00\u{202F}PM.png") == "Screenshot 2026-11-29 at 9.41.00 PM.png", "odd spaces made plain")
        let long = String(repeating: "x", count: 300) + ".heic"
        check(SharedInbox.safeName(long).count == 120 && SharedInbox.safeName(long).hasSuffix(".heic"), "long names cut, extension kept")
        check(SharedInbox.mime(for: "IMG_1.HEIC") == "image/heic", "HEIC stays HEIC")
        check(SharedInbox.mime(for: "plate.3mf") != "", "unknown types still get a type")
        check(SharedInbox.mime(for: "noext") == "application/octet-stream", "no extension is octet-stream")

        // Copying: big files by the file system (never read whole), same bytes; name clashes keep both; folders zip.
        let src = root.appendingPathComponent("src", isDirectory: true)
        let dst = root.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        let big = src.appendingPathComponent("screen.mov")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: 300 * 1024 * 1024)   // 300 MB, sparse: far over an extension's memory
        try handle.seek(toOffset: 300 * 1024 * 1024 - 4)
        try handle.write(contentsOf: Data("tail".utf8))
        try handle.close()
        let copied = try SharedInbox.copyItem(big, into: dst, name: "screen.mov")
        check(ShareLoaderSize.of(copied) == 300 * 1024 * 1024, "300 MB copied whole")
        let tail = try FileHandle(forReadingFrom: copied)
        try tail.seek(toOffset: 300 * 1024 * 1024 - 4)
        let last = try tail.read(upToCount: 4)
        check(last == Data("tail".utf8), "same bytes at the end")
        try tail.close()
        let second = try SharedInbox.copyItem(big, into: dst, name: "screen.mov")
        check(second.lastPathComponent == "screen 2.mov", "same name twice keeps both: \(second.lastPathComponent)")
        let folder = src.appendingPathComponent("Plate B", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("solid".utf8).write(to: folder.appendingPathComponent("part.step"))
        let zipped = try SharedInbox.copyItem(folder, into: dst, name: "Plate B")
        check(zipped.lastPathComponent == "Plate B.zip", "a folder arrives as a zip: \(zipped.lastPathComponent)")
        let magic = try FileHandle(forReadingFrom: zipped).read(upToCount: 2)
        check(magic == Data([0x50, 0x4B]), "it is a real zip")

        // Directory: the gateway signed in now replaces its entry; other saved gateways keep theirs; a forgotten one
        // goes; signing out clears "current" but keeps saved gateways' chats for the account picker.
        let a1 = ShareDirectory.Account(server: mac, name: "frostbyte", bots: [.init(id: "default", name: "Hermes")],
                                        chats: [.init(profile: "default", session: "s1", title: "Plate B", lastActive: 10)], savedAt: Date())
        let b1 = ShareDirectory.Account(server: other, name: "mothership", bots: [.init(id: "default", name: "Hermes")],
                                        chats: [.init(profile: "default", session: "m1", title: "GPU box", lastActive: 5)], savedAt: Date())
        var dir = ShareDirectory().updated(current: a1, saved: [mac])
        check(dir.current == mac && dir.accounts.count == 1, "first write")
        dir = dir.updated(current: b1, saved: [mac, other])
        check(dir.current == other && dir.accounts.map(\.server) == [mac, other], "switching keeps the first gateway's chats")
        var blank = a1
        blank.chats = []
        blank.bots = []
        dir = dir.updated(current: blank, saved: [mac, other])
        check(dir.accounts.first { $0.server == mac }?.chats.map(\.session) == ["s1"], "a failed load doesn't erase chats")
        dir = dir.updated(current: nil, saved: [mac])
        check(dir.current == nil && dir.accounts.map(\.server) == [mac], "signed out: forgotten gateway dropped")
        let many = ShareDirectory.Account(server: mac, name: "frostbyte", bots: [],
                                          chats: (0..<500).map { .init(profile: "default", session: "s\($0)", title: "c\($0)", lastActive: Double($0)) },
                                          savedAt: Date())
        check(ShareDirectory().updated(current: many, saved: [mac]).accounts[0].chats.count == ShareDirectory.maxChats, "chat list capped")
        try store.writeDirectory(dir)
        check(store.readDirectory() == dir, "directory round-trips")
        check(ShareDirectory.name(for: mac) == "frostbyte", "gateway named by its machine")
        check(ShareDirectory.name(for: "http://100.84.176.61:9131") == "100.84.176.61", "IP addresses kept whole")

        // Search: by title or bot name, accents and case ignored, newest first.
        let chats: [ShareDirectory.Chat] = [.init(profile: "coder", session: "1", title: "Café menu", lastActive: 1),
                                            .init(profile: "default", session: "2", title: "Plate B", lastActive: 3),
                                            .init(profile: "default", session: "3", title: "Bookmarks", lastActive: 2)]
        let bots: [ShareDirectory.Bot] = [.init(id: "coder", name: "Coder"), .init(id: "default", name: "Hermes")]
        check(ShareDirectory.filter(chats, bots: bots, query: "").map(\.session) == ["2", "3", "1"], "newest first")
        check(ShareDirectory.filter(chats, bots: bots, query: "cafe").map(\.session) == ["1"], "accent-insensitive title")
        check(ShareDirectory.filter(chats, bots: bots, query: "CODER").map(\.session) == ["1"], "by bot name")
        check(ShareDirectory.filter(chats, bots: bots, query: "zzz").isEmpty, "no match")

        if failures > 0 { print("ShareInbox: \(failures) failed"); exit(1) }
        print("ShareInbox: all passed")
    }
}

enum ShareLoaderSize {
    static func of(_ url: URL) -> Int { (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1 }
}
