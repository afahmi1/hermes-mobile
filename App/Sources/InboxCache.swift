#if canImport(UIKit)
import UIKit
#endif
import SQLite3
import CryptoKit
import Compression
import Foundation

/// Protected first-page snapshots, isolated by server and login. Pagination and
/// live-run state stay in memory. iOS can evict the disk copy at any time.
struct InboxSnapshot: Codable {
    let sessions: [SessionSummary]
    let cursor: String?
    let savedAt: Date
}

struct TranscriptSnapshot: Codable {
    let messages: [StoredMessage]
    let savedAt: Date
    let hasOlder: Bool
    var nextOffset: Int?
    var validator: String?

    static let limit = 1024 * 1024
    private static let header = Data("HML1".utf8)

    // Keep small and legacy JSON pages readable. Limit expansion even for a damaged cache file.
    static func packed(_ json: Data) -> Data {
        guard json.count >= 4096,
              let compressed = try? (json as NSData).compressed(using: .lzfse) as Data,
              compressed.count + header.count < json.count else { return json }
        return header + compressed
    }

    static func unpack(_ data: Data) -> TranscriptSnapshot? {
        guard data.count <= limit else { return nil }
        var json = data
        if data.starts(with: header) {
            guard data.count > header.count else { return nil }
            json = Data(count: limit + 1)
            let size = json.withUnsafeMutableBytes { dst in
                data.withUnsafeBytes { src in
                    compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                        src.bindMemory(to: UInt8.self).baseAddress! + header.count, src.count - header.count,
                        nil, COMPRESSION_LZFSE)
                }
            }
            guard size > 0, size <= limit else { return nil }
            json.count = size
        }
        return try? JSONDecoder().decode(Self.self, from: json)
    }
}

struct ControlReceipt: Codable, Identifiable {
    let id: UUID
    let mode: String
    let text: String
    let at: Date
    /// Files that rode along with this follow-up. Absent in receipts saved by older builds.
    var files: Int? = nil
    /// Where it is now: "sent" (Hermes has it), "read" (a guide Hermes read at a pause), "next" (goes as the next
    /// message: a queued one after this reply, or a guide the reply finished before reading).
    var stage: String? = nil
    var readAt: Date? = nil

    /// The bridge's submission id for this receipt (a UUID without dashes, lowercase).
    var wireID: String { id.uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    var item: ChatItem {
        let base: String = switch (mode, stage) {
        case ("steer", "read"): "Read by Hermes"
        case ("steer", "next"): "Hermes finished first · sends next"
        case ("steer", _): "Guiding · Hermes reads it at its next step"
        case (_, "next"): "Up next"
        default: "Sends after this reply"
        }
        let attached = files.map { $0 == 1 ? " · 1 file" : " · \($0) files" } ?? ""
        var row = ChatItem(id: id.uuidString, kind: .control, text: text.isEmpty ? "Attachments" : text,
                           footer: base + ((files ?? 0) > 0 ? attached : ""), timestamp: (readAt ?? at).timeIntervalSince1970)
        row.annotation = stage ?? "sent"
        row.previews = SentPreviews.files(send: id.uuidString)
        return row
    }
}

struct SendAttachment: Codable, Hashable {
    let mime: String
    let filename: String
    let base64: String
    var sourceFormat: String? = nil
    /// Big files (screen recordings, videos, long audio) are never held in memory or written into JSON. They stay
    /// a file in the app's upload folder (stored by name: the app's container path changes on updates) and travel
    /// through the bridge's resumable upload. `sha256` and `size` describe that file.
    var localFile: String? = nil
    var sha256: String? = nil
    var size: Int? = nil
    /// Set only on a clip made for Hermes's video analysis (the person chose it). Any other video, MP4 included, is
    /// an ordinary file the agent watches its own way.
    var clip: Bool? = nil

    var isUpload: Bool { localFile != nil }
    var isClip: Bool { clip == true }
    var fileURL: URL? { localFile.map { UploadFiles.folder.appendingPathComponent($0) } }
    var byteCount: Int {
        if isUpload { return size ?? 0 }
        return base64.utf8.count / 4 * 3 - (base64.hasSuffix("==") ? 2 : base64.hasSuffix("=") ? 1 : 0)
    }
}

/// The app's private folder for files waiting to upload. Survives relaunch; excluded from backups.
enum UploadFiles {
    /// Sizes the connected Mac's bridge takes, refreshed from its media capabilities. The defaults are what every
    /// bridge so far accepts, so a send restored before the capabilities arrive still fits.
    struct Limits: Equatable {
        /// Files at or under this size ride inline; bigger ones use the resumable upload when the bridge has it.
        var inline = 8 * 1024 * 1024
        /// One PATCH of a resumable upload. Must fit the bridge's request body cap.
        var chunk = 8 * 1024 * 1024
        /// The most a Files-app video may be copied (not cloned) on the phone before it is sent.
        var copy = 256 * 1024 * 1024
    }
    private static let limitsLock = NSLock()
    nonisolated(unsafe) private static var current = Limits()
    static var limits: Limits {
        get { limitsLock.withLock { current } }
        set { limitsLock.withLock { current = newValue } }
    }
    static var inlineLimit: Int { limits.inline }

    static var folder: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HermesUploads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var u = url
            try? u.setResourceValues(values)
        }
        return url
    }

    /// Take a file into the upload folder (moving it when we own it) and fingerprint it without loading it whole.
    static func adopt(_ source: URL, filename: String, mime: String, move: Bool) throws -> SendAttachment {
        let ext = (filename as NSString).pathExtension
        let name = UUID().uuidString + (ext.isEmpty ? "" : "." + ext)
        let target = folder.appendingPathComponent(name)
        if move { try FileManager.default.moveItem(at: source, to: target) }
        else { try FileManager.default.copyItem(at: source, to: target) }
        // A copy keeps the source's date (a photo from 2019). The month-old cleanup reads this date, so it must
        // say when the file joined the upload folder, or a draft's attachment would look stale on day one.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
        #if !os(macOS)
        try? (target as NSURL).setResourceValue(URLFileProtection.completeUntilFirstUserAuthentication, forKey: .fileProtectionKey)
        #endif
        let handle = try FileHandle(forReadingFrom: target)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size = 0
        while let block = try handle.read(upToCount: 1024 * 1024), !block.isEmpty {
            hasher.update(data: block)
            size += block.count
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return SendAttachment(mime: mime, filename: filename, base64: "", localFile: name, sha256: digest, size: size)
    }

    /// Move an attachment that was built inline (a photo's JPEG bytes) into the upload folder, so a big batch
    /// travels through the resumable upload instead of one JSON body. Bytes are unchanged.
    static func promote(_ a: SendAttachment, filename: String, mime: String) throws -> SendAttachment {
        guard !a.isUpload, let data = Data(base64Encoded: a.base64) else { return a }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: tmp, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tmp) }
        var out = try adopt(tmp, filename: filename, mime: mime, move: false)
        out.sourceFormat = a.sourceFormat
        return out
    }

    /// The bridge-side id for this file: stable across retries and relaunches, so an upload always resumes.
    static func uploadID(_ a: SendAttachment) -> String {
        let key = [a.sha256 ?? "", a.filename, a.mime].joined(separator: "|")
        return String(SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32))
    }

    /// Remove upload copies a month old. Anything still waiting that long is stale; the person can pick it again.
    /// `keep`: files a draft or an unsent message still points at. They stay however old they are.
    static func prune(keep: Set<String>, now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-30 * 86400)
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for url in urls where !keep.contains(url.lastPathComponent) {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if date < cutoff { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// The upload-folder names these attachments use.
    static func names(_ attachments: [SendAttachment]) -> Set<String> { Set(attachments.compactMap(\.localFile)) }

    /// Delete the phone's copies of these attachments, except files still listed in `inUse`.
    static func discard(_ attachments: [SendAttachment], keeping inUse: Set<String> = []) {
        for name in names(attachments).subtracting(inUse) {
            // Only plain names inside the folder: a damaged record must never point the delete elsewhere.
            guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { continue }
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// The uploaded attachments whose file is no longer on the phone.
    static func missing(_ attachments: [SendAttachment]) -> [SendAttachment] {
        attachments.filter { a in a.isUpload && !(a.fileURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false) }
    }
}

struct PendingSend: Codable {
    let id: UUID
    let text: String
    let choice: RuntimeChoice
    let project: String?
    let attachments: [SendAttachment]?
    var composerText: String?
    var composerPastes: [PastedText]?
    var returningToComposer: Bool?
    /// A voice turn: the voice session that speaks its reply (nil for every text send).
    var voiceSession: String? = nil
    /// A voice turn's clock facts (how long after his last word it went out), kept so a retry sends the same ones.
    var voiceTiming: VoiceSendTiming? = nil
}

/// A message written while Hermes was busy (Send next) or meant to steer the running reply. It is saved
/// to disk before any network call, so closing the app, a crash or a dead connection never loses it, and
/// it goes out with the same submission ID on every retry, so a lost acknowledgment never duplicates it.
///
/// Life of one: on this phone (`admission == nil`) → on the Mac, held in Hermes's own queue in state.db
/// (`admission` set; survives bridge and gateway restarts) → started, at which point it leaves this list
/// and appears in the transcript. `problem` means the bridge refused it and the person must decide.
struct Outgoing: Codable, Identifiable, Equatable {
    var id: UUID
    var mode: String                 // "queue" or "steer"
    var text: String
    var attachments: [SendAttachment]?
    var choice: RuntimeChoice?
    var created: Date
    var attempts: Int = 0
    var admission: String? = nil
    var files: Int = 0
    var note: String? = nil
    var problem: String? = nil
    /// An edit typed after the original may already have reached the Mac: applied once that's confirmed.
    var edit: String? = nil
    /// A steer said out loud in voice mode (nil for typed ones).
    var spoken: Bool? = nil
    /// The voice session a spoken steer came from. If the reply it was meant for ends first, it goes as a new voice
    /// turn on that session, so the answer to it is spoken too (docs/voice/CONTRACT.md v1.1).
    var voiceSession: String? = nil

    var onMac: Bool { admission != nil }
    var label: String { text.isEmpty ? "\(files) attachment\(files == 1 ? "" : "s")" : text }
    /// The voice session to send it on as the next message: only a spoken steer has one.
    var voiceSessionForSend: String? { spoken == true ? voiceSession : nil }

    /// The one place that says what state a waiting message is in. Every screen and decision reads this,
    /// never the raw fields, so a new field can't create a state nobody handles.
    enum Phase: Equatable {
        case onPhone            // saved here, never tried
        case retrying           // tried, no answer yet: may or may not be on the Mac
        case needsYou(String)   // the bridge refused it; the person decides
        case onMac(String)      // in Hermes's queue under this admission
        case editPending(String) // an edit waits until the original's place is confirmed
    }

    var phase: Phase {
        if let problem { return .needsYou(problem) }
        if let edit, attempts > 0 || admission != nil { return .editPending(edit) }
        if let admission { return .onMac(admission) }
        return attempts > 0 ? .retrying : .onPhone
    }

    /// Transitions. Each returns the next value; nothing else mutates these fields.
    func attempted() -> Outgoing { var o = self; o.attempts += 1; return o }
    func accepted(admission: String, files: Int) -> Outgoing {
        // Attachments stay with it until it leaves the tray, so "Move back to message box" brings them back too.
        var o = self; o.admission = admission; o.files = files; o.problem = nil; return o
    }
    func refused(_ reason: String) -> Outgoing { var o = self; o.problem = reason.isEmpty ? "Hermes refused this message." : reason; return o }
    /// An edit: instant while it never left the phone, otherwise held until the Mac confirms where it is.
    func edited(_ text: String) -> Outgoing {
        var o = self
        switch phase {
        case .onPhone, .needsYou:
            o.text = text; o.problem = nil; o.edit = nil
        case .retrying, .onMac, .editPending:
            o.edit = text
        }
        return o
    }
    func editApplied(admission: String) -> Outgoing {
        var o = self; o.text = edit ?? text; o.edit = nil; o.admission = admission; return o
    }
    /// A steer whose reply ended becomes the next message, and says so.
    func demotedToQueue(note: String) -> Outgoing {
        var o = self
        if o.mode == "steer" { o.mode = "queue"; o.note = note }
        return o
    }
}

actor InboxDisk {
    static let shared = InboxDisk()
    #if os(macOS)
    // Standalone macOS model tests cannot request iOS Data Protection classes.
    private static let protectedWrite: Data.WritingOptions = .atomic
    #else
    private static let protectedWrite: Data.WritingOptions = [.atomic, .completeFileProtection]
    #endif
    /// A message is saved before it goes out, and voice mode and the wake phrase send with the phone locked in his pocket. iOS
    /// lets nobody write or read a file with complete protection then, so such a message never went out. It gets the class of
    /// the message box it could have been typed in (`ComposerDisk`). A cache can stay locked: it is filled again later.
    private static let messageWrite: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]

    private var forgotten = Set<String>()
    private var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("HermesInbox")
    }
    private func account(_ key: String) -> String { String(key.prefix(64)) }
    func forget(_ account: String) {
        forgotten.insert(account)
        try? FileManager.default.removeItem(at: outbox.appendingPathComponent(account))
        try? FileManager.default.removeItem(at: root.appendingPathComponent(account))
    }

    private func location(_ key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(account(key)).appendingPathComponent(digest)
    }

    func read(_ key: String) -> InboxSnapshot? {
        guard !forgotten.contains(account(key)), let data = try? Data(contentsOf: location(key)) else { return nil }
        return try? JSONDecoder().decode(InboxSnapshot.self, from: data)
    }

    // Outstanding submissions must survive OS cache eviction. They are device protected,
    // excluded from backups and removed once the final outcome has been received.
    private var outbox: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HermesOutbox")
    }

    private func pendingURL(_ key: String) -> URL {
        outbox.appendingPathComponent(account(key)).appendingPathComponent(location(key).lastPathComponent)
    }

    func pending(_ key: String) throws -> PendingSend? {
        guard !forgotten.contains(account(key)) else { throw APIError.notSignedIn }
        do { return try JSONDecoder().decode(PendingSend.self, from: Data(contentsOf: pendingURL(key))) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    func stage(_ send: PendingSend, key: String) throws {
        if let original = try pending(key), original.id != send.id {
            throw APIError.http(409, "This chat has a send awaiting confirmation. Open it again to reconnect.")
        }
        let url = pendingURL(key)
        var directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try JSONEncoder().encode(send).write(to: url, options: Self.messageWrite)
    }

    // Follow-ups have their own small file next to the first-send record. Files ride along only until the
    // Mac has them; after that the record is a few hundred bytes of text and IDs.
    private func outgoingURL(_ key: String) -> URL {
        pendingURL(key).appendingPathExtension("followups")
    }

    func outgoing(_ key: String) -> [Outgoing] {
        guard !forgotten.contains(account(key)), let data = try? Data(contentsOf: outgoingURL(key)) else { return [] }
        return (try? JSONDecoder().decode([Outgoing].self, from: data)) ?? []
    }

    func saveOutgoing(_ list: [Outgoing], key: String) throws {
        guard !forgotten.contains(account(key)) else { throw APIError.notSignedIn }
        let url = outgoingURL(key)
        if list.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var dir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        try JSONEncoder().encode(list).write(to: url, options: Self.messageWrite)
    }

    func acknowledge(_ id: UUID, key: String) throws {
        if try pending(key)?.id == id { try FileManager.default.removeItem(at: pendingURL(key)) }
    }

    /// Upload-folder files that a send or follow-up saved on this phone still needs. Nil when a record can't be
    /// read (the phone is locked, say): the caller must then keep every file rather than guess.
    func referencedUploads() -> Set<String>? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: outbox.path) else { return [] }
        guard let accounts = try? fm.contentsOfDirectory(at: outbox, includingPropertiesForKeys: nil) else { return nil }
        var names = Set<String>()
        for folder in accounts {
            var isFolder: ObjCBool = false
            guard fm.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else { continue }
            guard let records = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return nil }
            for record in records {
                guard let data = try? Data(contentsOf: record) else { return nil }
                if record.pathExtension == "followups" {
                    let list = (try? JSONDecoder().decode([Outgoing].self, from: data)) ?? []
                    names.formUnion(UploadFiles.names(list.flatMap { $0.attachments ?? [] }))
                } else if let send = try? JSONDecoder().decode(PendingSend.self, from: data) {
                    names.formUnion(UploadFiles.names(send.attachments ?? []))
                }
            }
        }
        return names
    }

    private func transcriptURL(_ key: String) -> URL {
        let url = location(key)
        return url.deletingLastPathComponent().appendingPathComponent("transcripts").appendingPathComponent(url.lastPathComponent)
    }

    func transcript(_ key: String) -> TranscriptSnapshot? {
        guard !forgotten.contains(account(key)) else { return nil }
        let url = transcriptURL(key)
        guard let data = try? Data(contentsOf: url),
              let snapshot = TranscriptSnapshot.unpack(data) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return snapshot
    }

    func saveTranscript(_ messages: [StoredMessage], at date: Date, key: String, hasOlder: Bool,
                        nextOffset: Int = 100, validator: String? = nil) {
        guard !forgotten.contains(account(key)) else { return }
        let url = transcriptURL(key)
        let directory = url.deletingLastPathComponent()
        let fs = FileManager.default
        do {
            try fs.createDirectory(at: directory, withIntermediateDirectories: true)
            var rows = messages[...]
            while true {
                let trimmed = rows.count < messages.count
                let snapshot = TranscriptSnapshot(messages: Array(rows), savedAt: date, hasOlder: hasOlder || trimmed,
                                                  nextOffset: trimmed ? 0 : nextOffset, validator: trimmed ? nil : validator)
                let data = try JSONEncoder().encode(snapshot)
                if data.count <= TranscriptSnapshot.limit {
                    try TranscriptSnapshot.packed(data).write(to: url, options: Self.protectedWrite)
                    break
                }
                guard rows.count > 1 else {
                    try? fs.removeItem(at: url)
                    return
                }
                rows = rows.suffix(rows.count / 2)
            }
            let files = try fs.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
            if files.count > 12 {
                let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
                for (old, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(12) { try? fs.removeItem(at: old) }
            }
        } catch { /* The next online read can refill an evicted or locked cache. */ }
    }

    func receipts(_ key: String) -> [ControlReceipt] {
        guard !forgotten.contains(account(key)), let data = try? Data(contentsOf: location(key)) else { return [] }
        return (try? JSONDecoder().decode([ControlReceipt].self, from: data)) ?? []
    }

    func replaceReceipts(_ rows: [ControlReceipt], key: String) throws {
        guard !forgotten.contains(account(key)) else { return }
        let url = location(key)
        if rows.isEmpty { try? FileManager.default.removeItem(at: url); return }
        try JSONEncoder().encode(Array(rows.suffix(80))).write(to: url, options: Self.protectedWrite)
    }

    func record(_ receipt: ControlReceipt, key: String) throws {
        guard !forgotten.contains(account(key)) else { return }
        let url = location(key)
        let rows = receipts(key).filter { $0.id != receipt.id } + [receipt]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Array(rows.suffix(80))).write(to: url, options: Self.protectedWrite)
    }

    func save(_ page: InboxSnapshot, key: String) {
        guard !forgotten.contains(account(key)) else { return }
        let url = location(key)
        do {
            if let previous = read(key), previous.savedAt > page.savedAt { return }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(page)
            try data.write(to: url, options: Self.protectedWrite)
        } catch { /* An evicted or locked cache is recoverable from the bridge. */ }
    }
}

// Drafts are user-authored data. Each committed edit replaces one protected row;
// typing never re-encodes or rewrites the files attached to the same draft.
//
// Folders are keyed by the gateway (its normalized address), never by the sign-in token: signing out, an expired
// login or re-pairing with a new token all find the same drafts again. Only an explicit delete removes them.
// Builds before 70 keyed folders by SHA256(server|token); `adopt` merges those into the gateway they belong to.
@MainActor
final class ComposerDisk {
    static let shared = ComposerDisk()
    enum Part: String, CaseIterable { case text, pastes, media }
    struct Snapshot {
        var id: UUID?
        var text = ""
        var pastes: [PastedText] = []
        var media: [SendAttachment] = []
        var isEmpty: Bool { text.isEmpty && pastes.isEmpty && media.isEmpty }
    }
    /// A gateway this phone knows: its draft key, address, and the token-keyed folder names older builds used.
    struct Gateway {
        let key: String
        let server: URL
        var legacyKeys: Set<String> = []
    }
    /// Drafts from an earlier sign-in that can't be matched to a gateway by themselves (several gateways saved).
    struct Orphan: Identifiable, Equatable {
        let id: String
        let drafts: Int
        let preview: String
    }
    private var databases: [String: OpaquePointer] = [:]
    let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HermesComposer")
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    /// Still encrypted at rest, and writable while the phone is locked once it has been unlocked after a restart.
    /// `.complete` (older builds) refused every save made with the screen locked.
    #if !os(macOS)
    private static let protection = FileProtectionType.completeUntilFirstUserAuthentication
    #endif
    private var servers: [String: URL] = [:]
    private var bridges: [String: String] = [:]
    private struct PendingKey: Hashable { let account: String; let scope: String; let part: Part }
    /// Edits that could not be written yet (storage unavailable). Kept for the life of the process, retried on every
    /// foreground, unlock and sign-in, and shown to readers so a chat reopened in the meantime still has them.
    private var unsaved: [PendingKey: (data: Data?, id: UUID)] = [:]
    private(set) var orphans: [Orphan] = []

    /// The draft folder for a gateway. Independent of the token, so a new sign-in finds the same drafts.
    nonisolated static func key(for server: URL) -> String {
        let origin = SavedGateways.origin(server) ?? server
        return "gw-" + SHA256.hash(data: Data(("gateway|" + origin.absoluteString).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Same as `key(for:)`, and remembers the address so the folder records which gateway it belongs to.
    func key(for server: URL) -> String {
        let key = Self.key(for: server)
        if servers[key] == nil {
            servers[key] = SavedGateways.origin(server) ?? server
            if let db = databases[key] { stampMeta(key, db) }
        }
        return key
    }

    /// The bridge's own id (`bridge_id` from /m/capabilities). Returns true when it was new for this gateway, so a
    /// folder from the same Mac under another address can be adopted.
    @discardableResult
    func noteBridge(_ id: String, for key: String) -> Bool {
        guard !id.isEmpty, bridges[key] != id else { return false }
        bridges[key] = id
        if let db = databases[key] { stampMeta(key, db) }
        return true
    }

    /// Large saves (a big paste) are encoded and written here, off the main thread.
    let writer = ComposerWriter()

    private func file(_ account: String) -> URL { root.appendingPathComponent(account).appendingPathComponent("drafts.sqlite") }

    /// Every read and write on the main thread first waits for the writer queue, so a big paste queued earlier is
    /// on disk before anything reads it or writes over it: one order for all saves. Costs nothing while idle.
    private func open(_ account: String, create: Bool) throws -> OpaquePointer? {
        writer.drain()
        return try openNow(account, create: create)
    }

    /// Wait until every queued background save has finished (tests, and anything about to read the files).
    func settleWrites() { writer.drain() }

    /// Encode and save one part on the writer queue. Saves of the same part keep their order and only the newest
    /// still queued is written (rapid edits cost one write). `done` runs on the main thread with the error, if any;
    /// a save that failed after encoding is kept like any other failed write and retried by `retryUnsaved()`.
    func writeLater(part: Part, account: String, scope: String, id: UUID,
                    encode: @escaping @Sendable () throws -> Data?, done: @escaping @MainActor (Error?) -> Void) {
        let key = PendingKey(account: account, scope: scope, part: part)
        do { _ = try openNow(account, create: true) } catch { done(error); return }   // folder and schema exist
        #if canImport(UIKit) && !os(macOS)
        // A save started as the app leaves the foreground still finishes before it is suspended.
        let app = UIApplication.shared
        var assertion = UIBackgroundTaskIdentifier.invalid
        assertion = app.beginBackgroundTask(withName: "Save draft") {
            if assertion != .invalid { app.endBackgroundTask(assertion); assertion = .invalid }
        }
        #endif
        writer.enqueue(file: file(account), key: "\(account)|\(scope)|\(part.rawValue)", scope: scope, part: part.rawValue,
                       id: id, encode: encode) { outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch outcome {
                    case .written: self.unsaved.removeValue(forKey: key); done(nil)
                    case .superseded: break
                    case .failed(let error, let data):
                        if let data { self.unsaved[key] = (data, id) }
                        done(error)
                    }
                    #if canImport(UIKit) && !os(macOS)
                    if assertion != .invalid { app.endBackgroundTask(assertion); assertion = .invalid }
                    #endif
                }
            }
        }
    }

    private func openNow(_ account: String, create: Bool) throws -> OpaquePointer? {
        if let db = databases[account] { return db }
        var folder = root.appendingPathComponent(account)
        let file = folder.appendingPathComponent("drafts.sqlite")
        if !create && !FileManager.default.fileExists(atPath: file.path) { return nil }
        #if os(macOS)
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #else
        let attributes: [FileAttributeKey: Any] = [.protectionKey: Self.protection]
        #endif
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: attributes)
        #if !os(macOS)
        try? FileManager.default.setAttributes([.protectionKey: Self.protection], ofItemAtPath: folder.path)
        #endif
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        var handle: OpaquePointer?
        guard sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let db = handle else { sqlite3_close(handle); throw CocoaError(.fileWriteUnknown) }
        sqlite3_busy_timeout(db, 3_000)   // the writer queue has its own connection to the same file
        let schema = """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS returned_sends(scope TEXT PRIMARY KEY, submission TEXT NOT NULL) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS drafts(scope TEXT, part TEXT, id TEXT NOT NULL, value BLOB NOT NULL,
                PRIMARY KEY(scope, part)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
            """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileWriteUnknown)
        }
        #if !os(macOS)
        // Files made by older builds keep their class until changed: move them to the lock-friendly one too.
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.setAttributes([.protectionKey: Self.protection], ofItemAtPath: file.path + suffix)
        }
        #endif
        databases[account] = db
        stampMeta(account, db)
        return db
    }

    /// Records which gateway a folder belongs to, so it can always be matched again whatever the token was.
    private func stampMeta(_ account: String, _ db: OpaquePointer) {
        var pairs: [(String, String)] = []
        if let server = servers[account] { pairs.append(("server", server.absoluteString)) }
        if let bridge = bridges[account] { pairs.append(("bridge", bridge)) }
        for (key, value) in pairs {
            _ = try? withStatement(db, "INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)", [key, value]) { sqlite3_step($0) }
        }
    }

    private func meta(_ db: OpaquePointer) throws -> [String: String] {
        try withStatement(db, "SELECT key,value FROM meta", []) { stmt in
            var out: [String: String] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                out[String(cString: sqlite3_column_text(stmt, 0))] = String(cString: sqlite3_column_text(stmt, 1))
            }
            return out
        }
    }

    private func withStatement<T>(_ db: OpaquePointer, _ sql: String, _ strings: [String],
                                  _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_finalize(stmt) }
        for (i, value) in strings.enumerated() {
            guard sqlite3_bind_text(stmt, Int32(i + 1), value, -1, transient) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
        return try body(stmt)
    }

    func read(_ account: String, scope: String) throws -> Snapshot {
        var snapshot = try readDisk(account, scope: scope)
        for (key, value) in unsaved where key.account == account && key.scope == scope {
            Self.apply(value.data, part: key.part, to: &snapshot)
            snapshot.id = snapshot.id ?? value.id
        }
        return snapshot
    }

    private static func apply(_ data: Data?, part: Part, to snapshot: inout Snapshot) {
        switch part {
        case .text: snapshot.text = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
        case .pastes: snapshot.pastes = data.flatMap { try? JSONDecoder().decode([PastedText].self, from: $0) } ?? []
        case .media: snapshot.media = data.flatMap { try? JSONDecoder().decode([SendAttachment].self, from: $0) } ?? []
        }
    }

    private func readDisk(_ account: String, scope: String) throws -> Snapshot {
        var snapshot = Snapshot()
        guard let db = try open(account, create: false) else { return snapshot }
        return try withStatement(db, "SELECT part,id,value FROM drafts WHERE scope=?", [scope]) { stmt in
            var status = sqlite3_step(stmt)
            while status == SQLITE_ROW {
                let part = String(cString: sqlite3_column_text(stmt, 0))
                snapshot.id = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 1)))
                let data = Data(bytes: sqlite3_column_blob(stmt, 2), count: Int(sqlite3_column_bytes(stmt, 2)))
                switch Part(rawValue: part) {
                case .text: snapshot.text = String(decoding: data, as: UTF8.self)
                case .pastes: snapshot.pastes = try JSONDecoder().decode([PastedText].self, from: data)
                case .media: snapshot.media = try JSONDecoder().decode([SendAttachment].self, from: data)
                case nil: break
                }
                status = sqlite3_step(stmt)
            }
            guard status == SQLITE_DONE else { throw CocoaError(.fileReadUnknown) }
            return snapshot
        }
    }

    /// Save one part. If storage refuses, the edit is kept in memory and written by the next `retryUnsaved()`;
    /// the error still reaches the caller so it can say so.
    func write(_ data: Data?, part: Part, account: String, scope: String, id: UUID) throws {
        let key = PendingKey(account: account, scope: scope, part: part)
        do {
            try store(data, part: part, account: account, scope: scope, id: id)
            unsaved.removeValue(forKey: key)
        } catch {
            unsaved[key] = (data, id)
            throw error
        }
    }

    /// Keep an edit to write once storage can be read again (a draft that couldn't be opened yet).
    func stash(_ data: Data?, part: Part, account: String, scope: String, id: UUID) {
        unsaved[PendingKey(account: account, scope: scope, part: part)] = (data, id)
    }

    var hasUnsaved: Bool { !unsaved.isEmpty }

    /// Write every edit that failed earlier. Returns true when nothing is left waiting.
    @discardableResult
    func retryUnsaved() -> Bool {
        for (key, value) in unsaved {
            do {
                try store(value.data, part: key.part, account: key.account, scope: key.scope, id: value.id)
                unsaved.removeValue(forKey: key)
            } catch { continue }
        }
        return unsaved.isEmpty
    }

    private func store(_ data: Data?, part: Part, account: String, scope: String, id: UUID) throws {
        guard let db = try open(account, create: data != nil) else { return }
        let sql = data == nil ? "DELETE FROM drafts WHERE scope=? AND part=?" :
            "INSERT OR REPLACE INTO drafts(scope,part,id,value) VALUES(?,?,?,?)"
        try withStatement(db, sql, [scope, part.rawValue] + (data == nil ? [] : [id.uuidString])) { stmt in
            if let data {
                let status = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 4, $0.baseAddress, Int32($0.count), transient) }
                guard status == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    private func save(_ snapshot: Snapshot, account: String, scope: String, id: UUID) throws {
        try store(snapshot.text.isEmpty ? nil : Data(snapshot.text.utf8), part: .text, account: account, scope: scope, id: id)
        try store(snapshot.pastes.isEmpty ? nil : JSONEncoder().encode(snapshot.pastes), part: .pastes, account: account, scope: scope, id: id)
        try store(snapshot.media.isEmpty ? nil : JSONEncoder().encode(snapshot.media), part: .media, account: account, scope: scope, id: id)
    }

    /// The return receipt commits in the same transaction as the restored draft. If the phone
    /// quits before it removes the outbox record, replay preserves any newer composer edits.
    func restoreSend(_ send: PendingSend, account: String, scope: String, id: UUID) throws -> Snapshot {
        guard let db = try open(account, create: true),
              sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { if sqlite3_get_autocommit(db) == 0 { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
        var snapshot = try read(account, scope: scope)
        let duplicate = try withStatement(db, "SELECT 1 FROM returned_sends WHERE scope=? AND submission=?",
                                          [scope, send.id.uuidString]) { stmt in
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw CocoaError(.fileReadUnknown)
            }
        }
        if !duplicate {
            let text = send.composerText ?? send.text
            let pastes = send.composerPastes ?? []
            if snapshot.text.isEmpty { snapshot.text = text }
            else if snapshot.text != text, !text.isEmpty { snapshot.pastes.insert(PastedText(id: send.id, text: text), at: 0) }
            let existingIDs = Set(snapshot.pastes.map(\.id))
            snapshot.pastes += pastes.filter { !existingIDs.contains($0.id) }
            if let files = send.attachments {
                snapshot.media = files + snapshot.media.filter { !files.contains($0) }
            }
            try save(snapshot, account: account, scope: scope, id: snapshot.id ?? id)
            try withStatement(db, "INSERT OR REPLACE INTO returned_sends(scope,submission) VALUES(?,?)", [scope, send.id.uuidString]) {
                guard sqlite3_step($0) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
            }
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        for part in Part.allCases { unsaved.removeValue(forKey: PendingKey(account: account, scope: scope, part: part)) }
        return snapshot
    }

    private func folders() -> [String]? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        guard let urls = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return nil }
        return urls.filter { url in
            var isFolder: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
        }.map(\.lastPathComponent).sorted()
    }

    /// Upload-folder files any saved draft (every account) still shows as an attachment. Nil when a draft
    /// database can't be read: the caller must then keep every file rather than guess.
    func referencedUploads() -> Set<String>? {
        guard let folders = folders() else { return nil }
        var names = Set<String>()
        for (_, value) in unsaved where value.data != nil {
            names.formUnion(UploadFiles.names(value.data.flatMap { try? JSONDecoder().decode([SendAttachment].self, from: $0) } ?? []))
        }
        for folder in folders {
            do {
                guard let db = try open(folder, create: false) else { continue }
                let found = try withStatement(db, "SELECT value FROM drafts WHERE part=?", [Part.media.rawValue]) { stmt -> Set<String> in
                    var found = Set<String>()
                    var status = sqlite3_step(stmt)
                    while status == SQLITE_ROW {
                        let data = Data(bytes: sqlite3_column_blob(stmt, 0), count: Int(sqlite3_column_bytes(stmt, 0)))
                        found.formUnion(UploadFiles.names((try? JSONDecoder().decode([SendAttachment].self, from: data)) ?? []))
                        status = sqlite3_step(stmt)
                    }
                    guard status == SQLITE_DONE else { throw CocoaError(.fileReadUnknown) }
                    return found
                }
                names.formUnion(found)
            } catch {
                return nil
            }
        }
        return names
    }

    /// Every scope ("bot|session/id") holding unsent text, pastes or files, for the inbox marker.
    func scopes(_ account: String) -> Set<String> {
        var scopes = Set(unsaved.filter { $0.key.account == account && $0.value.data != nil }.map(\.key.scope))
        guard let db = try? open(account, create: false) else { return scopes }
        let found = try? withStatement(db, "SELECT DISTINCT scope FROM drafts", []) { stmt -> Set<String> in
            var scopes = Set<String>()
            while sqlite3_step(stmt) == SQLITE_ROW { scopes.insert(String(cString: sqlite3_column_text(stmt, 0))) }
            return scopes
        }
        scopes.formUnion(found ?? [])
        return scopes
    }

    func move(_ account: String, from: String, to: String, id: UUID) throws {
        for part in Part.allCases {
            if let value = unsaved.removeValue(forKey: PendingKey(account: account, scope: from, part: part)) {
                unsaved[PendingKey(account: account, scope: to, part: part)] = value
            }
        }
        guard let db = try open(account, create: false) else { return }
        try withStatement(db, "UPDATE drafts SET scope=? WHERE scope=? AND id=?", [to, from, id.uuidString]) { stmt in
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    private func close(_ account: String) {
        writer.close(file: file(account))
        if let db = databases.removeValue(forKey: account) { sqlite3_close(db) }
    }

    /// Delete every draft saved for one folder. Only an explicit choice in Settings calls this: signing out,
    /// removing a gateway or a new token never deletes drafts.
    func deleteAll(_ account: String) {
        close(account)
        unsaved = unsaved.filter { $0.key.account != account }
        try? FileManager.default.removeItem(at: root.appendingPathComponent(account))
        orphans.removeAll { $0.id == account }
    }

    // MARK: adoption of folders from older builds and other sign-ins

    private struct Row { let scope: String; let part: Part; let id: UUID?; let value: Data }

    private func rows(_ db: OpaquePointer) throws -> [Row] {
        try withStatement(db, "SELECT scope,part,id,value FROM drafts", []) { stmt in
            var out: [Row] = []
            var status = sqlite3_step(stmt)
            while status == SQLITE_ROW {
                if let part = Part(rawValue: String(cString: sqlite3_column_text(stmt, 1))) {
                    out.append(Row(scope: String(cString: sqlite3_column_text(stmt, 0)), part: part,
                                   id: UUID(uuidString: String(cString: sqlite3_column_text(stmt, 2))),
                                   value: Data(bytes: sqlite3_column_blob(stmt, 3), count: Int(sqlite3_column_bytes(stmt, 3)))))
                }
                status = sqlite3_step(stmt)
            }
            guard status == SQLITE_DONE else { throw CocoaError(.fileReadUnknown) }
            return out
        }
    }

    /// When the folder last changed: the newer of two conflicting drafts stays in the message box.
    private func touched(_ account: String) -> Date {
        let folder = root.appendingPathComponent(account)
        let names = ["drafts.sqlite", "drafts.sqlite-wal"]
        return names.compactMap {
            (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent($0).path))?[.modificationDate] as? Date
        }.max() ?? .distantPast
    }

    /// Two drafts for the same chat: nothing is dropped. The newer text stays in the box, the other becomes a pasted
    /// chunk above it; pasted chunks and attachments from both are kept once each.
    static func combine(newer: Snapshot, older: Snapshot) -> Snapshot {
        var out = newer
        if out.text.isEmpty { out.text = older.text }
        else if !older.text.isEmpty, older.text != out.text, !out.pastes.contains(where: { $0.text == older.text }) {
            out.pastes.insert(PastedText(text: older.text), at: 0)
        }
        let ids = Set(out.pastes.map(\.id))
        out.pastes += older.pastes.filter { p in !ids.contains(p.id) && !out.pastes.contains { $0.text == p.text && $0.quote == p.quote && $0.answer == p.answer } }
        out.media += older.media.filter { !out.media.contains($0) }
        out.id = newer.id ?? older.id
        return out
    }

    /// Move every draft in `source` into `target`, merging per chat, then remove `source`. All or nothing: if any
    /// step fails, both folders stay as they were and the next attempt starts over.
    func merge(_ source: String, into target: String) throws {
        guard source != target, let src = try open(source, create: false) else { return }
        let incoming = try rows(src)
        let receipts = try withStatement(src, "SELECT scope,submission FROM returned_sends", []) { stmt in
            var out: [(String, String)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append((String(cString: sqlite3_column_text(stmt, 0)), String(cString: sqlite3_column_text(stmt, 1))))
            }
            return out
        }
        if !incoming.isEmpty || !receipts.isEmpty {
            let sourceNewer = touched(source) > touched(target)
            guard let dst = try open(target, create: true),
                  sqlite3_exec(dst, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            defer { if sqlite3_get_autocommit(dst) == 0 { sqlite3_exec(dst, "ROLLBACK", nil, nil, nil) } }
            for (scope, list) in Dictionary(grouping: incoming, by: \.scope) {
                var theirs = Snapshot()
                for row in list {
                    Self.apply(row.value, part: row.part, to: &theirs)
                    theirs.id = theirs.id ?? row.id
                }
                let ours = try readDisk(target, scope: scope)
                let merged = ours.isEmpty ? theirs
                    : sourceNewer ? Self.combine(newer: theirs, older: ours) : Self.combine(newer: ours, older: theirs)
                try save(merged, account: target, scope: scope, id: (ours.isEmpty ? theirs.id : ours.id) ?? UUID())
            }
            for (scope, submission) in receipts {
                try withStatement(dst, "INSERT OR IGNORE INTO returned_sends(scope,submission) VALUES(?,?)", [scope, submission]) {
                    guard sqlite3_step($0) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
                }
            }
            guard sqlite3_exec(dst, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
        for (key, value) in unsaved where key.account == source {
            unsaved.removeValue(forKey: key)
            unsaved[PendingKey(account: target, scope: key.scope, part: key.part)] = value
        }
        close(source)
        try? FileManager.default.removeItem(at: root.appendingPathComponent(source))
    }

    /// Look at every folder of drafts on this phone and move each into the gateway it belongs to:
    ///  - a folder an older build keyed by a saved sign-in's token goes to that gateway;
    ///  - a folder whose recorded server or bridge id matches a known gateway under another key goes there;
    ///  - an older build's folder whose token is gone goes to the gateway signed in now when it is the only one
    ///    the phone knows; otherwise it is listed in `orphans` for the person to place (Settings), never deleted.
    /// A folder that can't be read yet (phone locked) is left for the next try. Returns the keys that gained drafts.
    @discardableResult
    func adopt(_ gateways: [Gateway], current: String?) -> Set<String> {
        var known: [String: Gateway] = [:]
        for g in gateways {
            if var seen = known[g.key] { seen.legacyKeys.formUnion(g.legacyKeys); known[g.key] = seen } else { known[g.key] = g }
            if servers[g.key] == nil { servers[g.key] = g.server }
        }
        var changed = Set<String>()
        var left: [Orphan] = []
        for name in folders() ?? [] where known[name] == nil {
            var target: String?
            if let g = known.values.first(where: { $0.legacyKeys.contains(name) }) { target = g.key }
            let info: [String: String]
            let drafts: [Row]
            do {
                guard let db = try open(name, create: false) else { continue }
                info = (try? meta(db)) ?? [:]
                drafts = try rows(db)
            } catch { continue }
            if target == nil, let bridge = info["bridge"] {
                target = known.keys.sorted().first { bridges[$0] == bridge }
            }
            if target == nil, let server = info["server"].flatMap(URL.init(string:)) {
                let home = Self.key(for: server)
                if home == name { continue }   // a gateway that isn't signed in now keeps its drafts for later
                target = known[home] != nil ? home : nil
            }
            if target == nil, name.hasPrefix("gw-") { continue }
            if target == nil, drafts.isEmpty {
                close(name)
                try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
                continue
            }
            if target == nil, known.count == 1, let current, known[current] != nil { target = current }
            if let target {
                do { try merge(name, into: target); changed.insert(target) } catch { continue }
            } else {
                left.append(Self.orphan(name, drafts))
            }
        }
        orphans = left
        return changed
    }

    private static func orphan(_ name: String, _ rows: [Row]) -> Orphan {
        let text = rows.first { $0.part == .text }.map { String(decoding: $0.value, as: UTF8.self) }
            ?? rows.first { $0.part == .pastes }.flatMap { (try? JSONDecoder().decode([PastedText].self, from: $0.value))?.first?.text }
            ?? "Attachments"
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return Orphan(id: name, drafts: Set(rows.map(\.scope)).count, preview: String(line.prefix(80)))
    }
}

// MARK: - Queued actions

/// A chat action taken while the Mac couldn't be reached: archive, pin, flags, pinned messages. Every one sets a
/// final state ("archived = true"), so sending it twice changes nothing, and they can be replayed safely in order.
struct QueuedAction: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case flags, pinMessage, unpinMessage, withdraw }
    var id = UUID()
    let account: String
    let kind: Kind
    let profile: String
    var ids: [String] = []
    var fields: [String: Bool] = [:]
    var confirmPins = false
    var session: String? = nil
    var message: Int? = nil
    /// withdraw: the queued message's admission on the Mac, if known, and the phone's own id for it.
    var admission: String? = nil
    var submission: String? = nil
    var created = Date()
    var attempts = 0
    var problem: String? = nil

    var summary: String {
        switch kind {
        case .flags:
            let what = fields.map { key, on in
                switch key {
                case "archived": return on ? "Archive" : "Unarchive"
                case "pinned": return on ? "Pin" : "Unpin"
                default: return (on ? "Set " : "Clear ") + key
                }
            }.sorted().joined(separator: ", ")
            return ids.count == 1 ? what + " chat" : what + " \(ids.count) chats"
        case .pinMessage: return "Pin a message"
        case .unpinMessage: return "Unpin a message"
        case .withdraw: return "Take back a queued message"
        }
    }
}

/// Saved to disk the moment an action is queued; replayed oldest first whenever the Mac answers again.
@MainActor @Observable
final class ActionQueue {
    static let shared = ActionQueue()
    private(set) var pending: [QueuedAction] = []
    private var running = false
    private var retry: Task<Void, Never>?
    private var delay: Double = 2

    private var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HermesOutbox").appendingPathComponent("actions.json")
    }

    init() {
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([QueuedAction].self, from: data) {
            pending = saved
        }
    }

    /// Waiting actions for the signed-in gateway (another gateway's actions stay put for when you switch back).
    var mine: [QueuedAction] { pending.filter { $0.account == API.shared.accountID } }

    private func save() {
        let dir = file.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var d = dir
        try? d.setResourceValues(values)
        if pending.isEmpty { try? FileManager.default.removeItem(at: file); return }
        #if os(macOS)
        try? JSONEncoder().encode(pending).write(to: file, options: .atomic)
        #else
        try? JSONEncoder().encode(pending).write(to: file, options: [.atomic, .completeFileProtection])
        #endif
    }

    /// True when the error means "couldn't reach the Mac", as opposed to the Mac saying no.
    static func isOffline(_ error: Error) -> Bool {
        if error is URLError { return true }
        if (error as? UploadProblem)?.isTransient == true { return true }
        if case APIError.http(let code, _) = error { return code == 0 || code == 502 || code == 503 || code == 504 }
        return false
    }

    /// Run an action now; if the Mac can't be reached, save it and return `.queued`.
    enum Outcome { case done, queued, failed(Error) }
    func perform(_ action: QueuedAction) async -> Outcome {
        do {
            try await Self.send(action)
            return .done
        } catch where Self.isOffline(error) {
            pending.append(action)
            save()
            schedule()
            return .queued
        } catch {
            return .failed(error)
        }
    }

    static func send(_ action: QueuedAction) async throws {
        let api = API.shared
        guard api.accountID == action.account else { throw APIError.notSignedIn }
        switch action.kind {
        case .flags:
            do {
                let result = try await api.updateSessions(profile: action.profile, ids: action.ids, fields: action.fields,
                                                          confirmPins: action.confirmPins)
                // Some chats missed because Hermes was restarting: keep the whole action and send it again
                // (archiving an archived chat is harmless).
                if !result.unreachable.isEmpty { throw APIError.http(503, "Hermes is restarting") }
                if let first = result.errors.values.first, result.updated.isEmpty { throw APIError.http(409, first) }
            } catch APIError.http(404, _) {
                for id in action.ids { try await api.updateSession(profile: action.profile, session: id, fields: action.fields) }
            }
        case .pinMessage:
            _ = try await api.pin(profile: action.profile, session: action.session ?? "", message: action.message ?? 0)
        case .unpinMessage:
            _ = try await api.unpin(profile: action.profile, session: action.session ?? "", message: action.message ?? 0)
        case .withdraw:
            // By admission when the Mac told us it; otherwise by the phone's own id (the bridge looks it up).
            let target = action.admission ?? "sub-" + (action.submission ?? "")
            do {
                _ = try await api.queueAction(profile: action.profile, session: action.session ?? "", admission: target, action: "cancel")
            } catch APIError.http(404, _) {
                // Not on the Mac (never arrived, or already gone): nothing to take back.
            } catch APIError.http(409, _) {
                throw APIError.http(409, "Hermes had already started it. Your copy is back in the message box.")
            }
        }
    }

    /// Replay everything waiting for this gateway, oldest first. Stops at the first one the Mac can't take yet.
    func flush() async {
        guard !running else { return }
        running = true
        defer { running = false; schedule() }
        for action in mine where action.problem == nil {
            do {
                try await Self.send(action)
                pending.removeAll { $0.id == action.id }
                save()
                delay = 2
            } catch where Self.isOffline(error) {
                if let i = pending.firstIndex(where: { $0.id == action.id }) { pending[i].attempts += 1 }
                save()
                return
            } catch {
                if let i = pending.firstIndex(where: { $0.id == action.id }) { pending[i].problem = error.localizedDescription }
                save()
            }
        }
    }

    func discard(_ id: UUID) { pending.removeAll { $0.id == id }; save() }

    /// Wake now (app foreground, network back); otherwise back off quietly up to 30 s.
    func wake() { delay = 2; Task { await flush() } }
    /// Cheap to call on every successful contact with the Mac: only does anything when something is waiting.
    func wakeIfWaiting() { if mine.contains(where: { $0.problem == nil }), !running { wake() } }

    private func schedule() {
        retry?.cancel()
        guard mine.contains(where: { $0.problem == nil }) else { return }
        let wait = delay
        delay = min(10, delay * 2)  // the 15 s health check also wakes it the moment the Mac answers
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }
}


/// The composer's background writer: one serial queue with its own SQLite connection per drafts file. Only
/// `ComposerDisk` uses it, and the main thread drains it before touching the same files.
final class ComposerWriter: @unchecked Sendable {
    enum Outcome { case written, superseded, failed(Error, Data?) }

    private let queue = DispatchQueue(label: "wtf.zayd.hermesmobile.composer-writer", qos: .userInitiated)
    private let lock = NSLock()
    private var generations: [String: Int] = [:]          // guarded by `lock`
    private var handles: [String: OpaquePointer] = [:]    // only touched on `queue`
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Blocks until everything queued so far has run. Immediate when the queue is idle.
    func drain() { queue.sync {} }

    func close(file: URL) {
        queue.sync { if let db = handles.removeValue(forKey: file.path) { sqlite3_close(db) } }
    }

    func enqueue(file: URL, key: String, scope: String, part: String, id: UUID,
                 encode: @escaping @Sendable () throws -> Data?, done: @escaping @Sendable (Outcome) -> Void) {
        let generation: Int = lock.withLock {
            let next = (generations[key] ?? 0) + 1
            generations[key] = next
            return next
        }
        queue.async { [self] in
            // A newer save of the same part is already queued: it writes the latest state, this one is skipped.
            if lock.withLock({ generations[key] != generation }) { done(.superseded); return }
            var data: Data?
            do { data = try encode() } catch { done(.failed(error, nil)); return }
            do {
                try store(data, file: file, scope: scope, part: part, id: id)
                done(.written)
            } catch {
                done(.failed(error, data))
            }
        }
    }

    private func handle(_ file: URL) throws -> OpaquePointer {
        if let db = handles[file.path] { return db }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle); throw CocoaError(.fileWriteUnknown)
        }
        sqlite3_busy_timeout(db, 3_000)
        // Per-connection settings must match the main connection's: freed pages are zeroed, WAL with NORMAL sync.
        sqlite3_exec(db, "PRAGMA synchronous=NORMAL; PRAGMA secure_delete=ON;", nil, nil, nil)
        handles[file.path] = db
        return db
    }

    private func store(_ data: Data?, file: URL, scope: String, part: String, id: UUID) throws {
        let db = try handle(file)
        let sql = data == nil ? "DELETE FROM drafts WHERE scope=? AND part=?" :
            "INSERT OR REPLACE INTO drafts(scope,part,id,value) VALUES(?,?,?,?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_finalize(stmt) }
        for (i, value) in ([scope, part] + (data == nil ? [] : [id.uuidString])).enumerated() {
            guard sqlite3_bind_text(stmt, Int32(i + 1), value, -1, transient) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
        if let data {
            let status = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 4, $0.baseAddress, Int32($0.count), transient) }
            guard status == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
    }
}
