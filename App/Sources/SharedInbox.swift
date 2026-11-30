import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// The hand-off between the Share extension and the app, through their shared App Group folder.
///
/// The extension never talks to the Mac. It copies what was shared into `Shares/.incoming-<id>/`, writes a
/// manifest last, then renames the folder to `Shares/<id>/`: that rename is the commit, so the app only ever sees a
/// complete share. The app takes committed shares on launch, on foreground and from `prometheus://share/<id>`,
/// clones their files into its upload folder and puts them in the chat's outbox under ids derived from the share
/// id. Only once the outbox has them on disk is the share folder deleted. A share taken twice (the app killed between
/// the outbox write and the delete) reuses the same ids, so the outbox and the bridge both see a repeat, not a new
/// message.
///
/// The app also writes `directory.json` there: recent chats and bots per signed-in gateway, so the extension can
/// show where to send without a network call. Foundation only: the app, the extension and the Swift suites link it.
enum SharedInbox {
    /// `group.<bundle id>`, read from Info.plist (`HMAppGroup`) so forks with their own bundle id keep working.
    static var groupID: String {
        (Bundle.main.object(forInfoDictionaryKey: "HMAppGroup") as? String).flatMap { $0.isEmpty || $0.hasPrefix("$(") ? nil : $0 }
            ?? "group.wtf.zayd.hermesmobile"
    }

    /// The shared folder, or nil when the App Group isn't provisioned (then sharing is simply unavailable).
    static var groupFolder: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
    }

    static var store: ShareStore? { groupFolder.map { ShareStore(root: $0) } }

    /// A file name safe to keep inside the share folder: last path component, no separators, quotes or control
    /// characters, never empty, `.` or `..`, at most 120 characters with the extension kept.
    static func safeName(_ raw: String, fallback: String = "File") -> String {
        let banned = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:\"\u{0}"))
        var scalars = String.UnicodeScalarView()
        for s in raw.precomposedStringWithCanonicalMapping.unicodeScalars where !banned.contains(s) {
            scalars.append(s.properties.generalCategory == .spaceSeparator ? " " : s)
        }
        var name = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = fallback }
        if name.count > 120 {
            let ext = (name as NSString).pathExtension
            let keep = ext.isEmpty || ext.count > 16 ? "" : "." + ext
            name = String(name.prefix(120 - keep.count)) + keep
        }
        return name
    }

    /// The MIME type a file name implies; unknown types travel as octet-stream and keep their name.
    static func mime(for filename: String) -> String {
        let ext = (filename as NSString).pathExtension
        return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
    }

    /// A UUID derived from a share id and a message number: the same on every attempt, different per message.
    static func messageID(_ share: UUID, _ n: Int) -> UUID {
        if n == 0 { return share }
        var bytes = Array(SHA256.hash(data: Data((share.uuidString + "#\(n)").utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50  // version 5 layout, so it reads as an ordinary UUID
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let t = (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                 bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15])
        return UUID(uuid: t)
    }

    /// How one share becomes messages: photos in even groups of at most `images` (what Hermes looks at per
    /// message), every other file riding with the first message while it has room for `attachments`, the rest in
    /// further messages. Indexes into `items`, every item exactly once, in a stable order.
    static func plan(_ items: [ShareManifest.Item], images: Int, attachments: Int = 20) -> [[Int]] {
        let cap = max(1, attachments)
        let photos = items.indices.filter { items[$0].mime.hasPrefix("image/") }
        let others = items.indices.filter { !items[$0].mime.hasPrefix("image/") }
        var groups: [[Int]] = []
        if !photos.isEmpty {
            let limit = max(1, min(images, cap))
            let count = (photos.count + limit - 1) / limit
            let base = photos.count / count, extra = photos.count % count
            var start = 0
            for n in 0..<count {
                let size = base + (n < extra ? 1 : 0)
                groups.append(Array(photos[start..<(start + size)]))
                start += size
            }
        }
        var rest = others[...]
        if !groups.isEmpty {
            let room = cap - groups[0].count
            groups[0] += rest.prefix(max(0, room))
            rest = rest.dropFirst(max(0, room))
        }
        while !rest.isEmpty {
            groups.append(Array(rest.prefix(cap)))
            rest = rest.dropFirst(cap)
        }
        return groups
    }

    /// The words for message `n` of `total`: the person's words on the first, a short note on the rest.
    static func words(_ text: String, message n: Int, of total: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard total > 1 else { return trimmed }
        if n == 0 {
            let note = "(Shared in \(total) messages. Take them all in before answering in full.)"
            return trimmed.isEmpty ? note : trimmed + "\n\n" + note
        }
        return "Part \(n + 1) of \(total) of what I shared, continuing my earlier message."
    }

    /// Copy without reading the file into memory (APFS clones it; otherwise copyfile streams it). A folder becomes
    /// a zip, made by the system's coordinated "for uploading" read, so a shared folder arrives as one file.
    @discardableResult
    static func copyItem(_ source: URL, into folder: URL, name: String) throws -> URL {
        var isDir: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: source.path, isDirectory: &isDir)
        if isDir.boolValue {
            var zipped: URL?
            var copyError: Error?
            var coordinationError: NSError?
            let zipName = unique(safeName((name as NSString).pathExtension.lowercased() == "zip" ? name : name + ".zip"), in: folder)
            NSFileCoordinator().coordinate(readingItemAt: source, options: .forUploading, error: &coordinationError) { zip in
                do {
                    let target = folder.appendingPathComponent(zipName)
                    try FileManager.default.copyItem(at: zip, to: target)
                    zipped = target
                } catch { copyError = error }
            }
            if let error = coordinationError ?? copyError { throw error }
            guard let zipped else { throw CocoaError(.fileReadUnknown) }
            return zipped
        }
        let target = folder.appendingPathComponent(unique(safeName(name), in: folder))
        try FileManager.default.copyItem(at: source, to: target)
        return target
    }

    /// `name`, or `name 2.ext`, `name 3.ext`… so two shared files called IMG_0001.HEIC both survive.
    static func unique(_ name: String, in folder: URL) -> String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.appendingPathComponent(name).path) else { return name }
        let ext = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
        for n in 2... {
            let candidate = stem + " \(n)" + (ext.isEmpty ? "" : "." + ext)
            if !fm.fileExists(atPath: folder.appendingPathComponent(candidate).path) { return candidate }
        }
        return name
    }
}

/// Where a share goes: a chat that exists, or a new chat with a bot.
struct ShareTarget: Codable, Hashable {
    var profile: String
    var session: String?
    var title: String?
}

/// One committed share, as the extension wrote it. `version` lets a later app refuse a format it can't read
/// instead of guessing.
struct ShareManifest: Codable, Equatable {
    struct Item: Codable, Equatable {
        /// File name inside the share's `files/` folder (also what the agent sees).
        var file: String
        var mime: String
        var size: Int
        /// "photo", "video", "audio", "live-video" (the moving half of a Live Photo), "folder" (zipped) or "file".
        var kind: String
    }

    var version = 1
    let id: UUID
    let created: Date
    /// The gateway this share is for (its address), and how the extension named it.
    let server: String
    var serverName: String?
    var target: ShareTarget
    var text: String
    var items: [Item]

    /// Same server, chat, words and files (by name and size): what "shared the same thing twice" means.
    var fingerprint: String {
        let parts = [server, target.profile, target.session ?? "new", text.trimmingCharacters(in: .whitespacesAndNewlines)]
            + items.map { "\($0.file)|\($0.size)" }
        return SHA256.hash(data: Data(parts.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// What the app tells the extension about each signed-in gateway. Titles only; no tokens, no message text.
struct ShareDirectory: Codable, Equatable {
    struct Bot: Codable, Equatable, Hashable { let id: String; let name: String }
    struct Chat: Codable, Equatable, Hashable {
        let profile: String
        let session: String
        let title: String
        let lastActive: Double?
    }
    struct Account: Codable, Equatable {
        let server: String
        var name: String
        var bots: [Bot]
        var chats: [Chat]
        var savedAt: Date
    }

    var accounts: [Account] = []
    /// The gateway signed in now. Nil: signed out.
    var current: String?
    var savedAt = Date.distantPast

    static let maxChats = 200

    /// "frostbyte" for `https://frostbyte.tail0f4208.ts.net`.
    static func name(for server: String) -> String {
        guard let host = URL(string: server)?.host, !host.isEmpty else { return server }
        if host.allSatisfy({ $0.isNumber || $0 == "." || $0 == ":" }) { return host }
        return String(host.split(separator: ".").first ?? Substring(host))
    }

    /// The directory after the app reports `account` as signed in now (nil: signed out). Gateways no longer saved on
    /// this phone are dropped; other saved ones keep what was last written for them.
    func updated(current account: Account?, saved: [String], now: Date = Date()) -> ShareDirectory {
        var out = self
        let keep = Set(saved + (account.map { [$0.server] } ?? []))
        out.accounts.removeAll { !keep.contains($0.server) }
        if var account {
            account.chats = Array(account.chats.prefix(Self.maxChats))
            account.savedAt = now
            if let i = out.accounts.firstIndex(where: { $0.server == account.server }) {
                // Bots or chats that failed to load this time don't erase what the extension could show before.
                if account.bots.isEmpty { account.bots = out.accounts[i].bots }
                if account.chats.isEmpty { account.chats = out.accounts[i].chats }
                out.accounts[i] = account
            } else {
                out.accounts.append(account)
            }
        }
        out.current = account?.server
        out.savedAt = now
        return out
    }

    /// Chats matching a search, by title or bot name, newest first.
    static func filter(_ chats: [Chat], bots: [Bot], query: String) -> [Chat] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let sorted = chats.sorted { ($0.lastActive ?? 0) > ($1.lastActive ?? 0) }
        guard !q.isEmpty else { return sorted }
        let names = Dictionary(bots.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        return sorted.filter { chat in
            chat.title.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                || (names[chat.profile] ?? chat.profile).range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
}

/// The shared folder's layout and every operation on it. All file work; safe from any thread.
struct ShareStore {
    let root: URL

    var shares: URL { root.appendingPathComponent("Shares", isDirectory: true) }
    var directoryFile: URL { root.appendingPathComponent("directory.json") }
    var recentFile: URL { root.appendingPathComponent("recent-shares.json") }
    static let incomingPrefix = ".incoming-"
    static let manifestName = "manifest.json"

    private static var encoder: JSONEncoder {
        // Dates as plain numbers: exact to the sub-second, so a manifest reads back equal to what was written.
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }
    private static var decoder: JSONDecoder {
        JSONDecoder()
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    // MARK: directory

    func readDirectory() -> ShareDirectory? {
        guard let data = try? Data(contentsOf: directoryFile) else { return nil }
        return try? Self.decoder.decode(ShareDirectory.self, from: data)
    }

    func writeDirectory(_ directory: ShareDirectory) throws {
        try write(try Self.encoder.encode(directory), to: directoryFile)
    }

    // MARK: writing a share (extension)

    /// A fresh staging folder for one share. Its `files/` folder takes the copies.
    func begin(id: UUID = UUID()) throws -> (id: UUID, folder: URL, files: URL) {
        let folder = shares.appendingPathComponent(Self.incomingPrefix + id.uuidString, isDirectory: true)
        let files = folder.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        return (id, folder, files)
    }

    /// Write the manifest, then rename the staging folder into place. Before the rename the app ignores it; after,
    /// it is complete. A manifest whose files aren't all there is refused here rather than committed.
    @discardableResult
    func commit(_ manifest: ShareManifest, staging folder: URL) throws -> URL {
        let files = folder.appendingPathComponent("files")
        for item in manifest.items {
            guard item.file == SharedInbox.safeName(item.file),
                  FileManager.default.fileExists(atPath: files.appendingPathComponent(item.file).path) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: item.file])
            }
        }
        try write(try Self.encoder.encode(manifest), to: folder.appendingPathComponent(Self.manifestName))
        let committed = shares.appendingPathComponent(manifest.id.uuidString, isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: committed)
        remember(manifest)
        return committed
    }

    /// Drop a staging folder (the person cancelled, or the copy failed).
    func abandon(_ folder: URL) {
        guard folder.lastPathComponent.hasPrefix(Self.incomingPrefix) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: duplicate check (extension)

    struct Recent: Codable, Equatable { let fingerprint: String; let at: Date; let title: String? }

    func recent() -> [Recent] {
        guard let data = try? Data(contentsOf: recentFile) else { return [] }
        return (try? Self.decoder.decode([Recent].self, from: data)) ?? []
    }

    private func remember(_ manifest: ShareManifest, now: Date = Date()) {
        let rows = recent().filter { now.timeIntervalSince($0.at) < 86_400 } + [Recent(fingerprint: manifest.fingerprint, at: now, title: manifest.target.title)]
        try? write((try? Self.encoder.encode(Array(rows.suffix(30)))) ?? Data(), to: recentFile)
    }

    /// The same thing shared to the same chat within `window`: the extension asks before sending it again.
    func duplicate(of manifest: ShareManifest, now: Date = Date(), window: TimeInterval = 600) -> Recent? {
        let print = manifest.fingerprint
        return recent().last { $0.fingerprint == print && now.timeIntervalSince($0.at) < window }
    }

    // MARK: taking shares (app)

    /// Committed shares, oldest first. Unreadable or newer-format manifests are skipped (left in place).
    func pending() -> [(manifest: ShareManifest, folder: URL)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: shares.path)) ?? []
        var out: [(ShareManifest, URL)] = []
        for name in names where !name.hasPrefix(".") && UUID(uuidString: name) != nil {
            let folder = shares.appendingPathComponent(name, isDirectory: true)
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(Self.manifestName)),
                  let manifest = try? Self.decoder.decode(ShareManifest.self, from: data),
                  manifest.version <= 1, manifest.id.uuidString == name else { continue }
            out.append((manifest, folder))
        }
        return out.sorted { ($0.0.created, $0.0.id.uuidString) < ($1.0.created, $1.0.id.uuidString) }
    }

    func files(of folder: URL) -> URL { folder.appendingPathComponent("files", isDirectory: true) }

    /// Rewrite a committed share's manifest (a new chat now has its session id, so a retry goes to that chat).
    func update(_ manifest: ShareManifest, in folder: URL) throws {
        try write(try Self.encoder.encode(manifest), to: folder.appendingPathComponent(Self.manifestName))
    }

    /// The share is in the outbox: its folder goes.
    func finish(_ folder: URL) {
        guard UUID(uuidString: folder.lastPathComponent) != nil, folder.deletingLastPathComponent().standardizedFileURL == shares.standardizedFileURL else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Staging folders an extension left behind (it was killed mid-copy): removed after `age`.
    func sweep(now: Date = Date(), age: TimeInterval = 3600) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: shares.path)) ?? []
        for name in names where name.hasPrefix(Self.incomingPrefix) {
            let url = shares.appendingPathComponent(name)
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if now.timeIntervalSince(date) > age { try? FileManager.default.removeItem(at: url) }
        }
    }

    enum Outcome: Equatable {
        /// In the outbox (or sent): the share folder is deleted.
        case delivered
        /// Not now (signed out, another gateway, offline before a new chat existed): try again later.
        case keep
        /// A new chat was made for it: keep it, but a retry goes to this chat.
        case retarget(ShareTarget)
    }

    /// Hand every pending share for `server` to `deliver`, oldest first. Shares for other gateways wait for theirs.
    /// Returns the ids delivered.
    @discardableResult
    func drain(server: String?, deliver: (ShareManifest, URL) async -> Outcome) async -> [UUID] {
        sweep()
        guard let server else { return [] }
        var done: [UUID] = []
        for (manifest, folder) in pending() where manifest.server == server {
            switch await deliver(manifest, files(of: folder)) {
            case .delivered:
                finish(folder)
                done.append(manifest.id)
            case .keep:
                continue
            case .retarget(let target):
                var moved = manifest
                moved.target = target
                try? update(moved, in: folder)
            }
        }
        return done
    }
}
