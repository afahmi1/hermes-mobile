import Foundation

/// The Mac's backup of each unsent draft (bridge `drafts_v1`, `/m/drafts`).
///
/// The phone's own disk (`ComposerDisk`) is the primary copy. This keeps a second one on the bridge, so a draft
/// survives the phone itself: a reset, a replacement, a lost phone. Rules:
///  - a draft is pushed 1.5 s after typing pauses, and at once when the app leaves the foreground;
///  - it is deleted on the Mac only when the composer empties and nothing sent from it is still unconfirmed
///    (`ChatModel` decides), or the person discards it;
///  - nothing here ever blocks typing: work that can't reach the Mac waits in `pending.json` and is retried on
///    foreground, unlock, network change and sign-in.
@MainActor
final class DraftMirror {
    static let shared = DraftMirror()

    struct Draft: Codable, Equatable {
        var text: String
        var pastes: [PastedText]
        var attachments: [SendAttachment]
        /// When it was last edited on a phone (seconds since 1970). The bridge keeps the newest edit.
        var edited: Double
        var isEmpty: Bool { text.isEmpty && pastes.isEmpty && attachments.isEmpty }
    }

    /// One change waiting to reach the Mac. `draft == nil` is a delete of anything edited at or before `before`.
    struct Op: Codable, Equatable {
        let server: String
        let scope: String
        var draft: Draft?
        var before: Double
    }

    struct Transport {
        var put: @MainActor (URL, String, Draft) async throws -> Void
        var get: @MainActor (URL, String) async throws -> Draft?
        var delete: @MainActor (URL, String, Double) async throws -> Void
        /// Whether that gateway's bridge keeps drafts. Nil when it can't be asked right now.
        var supported: @MainActor (URL) async -> Bool?
    }

    var transport: Transport
    /// How long typing must pause before a push.
    var delay: Duration = .milliseconds(1500)
    private(set) var ops: [String: Op] = [:]
    private var timers: [String: Task<Void, Never>] = [:]
    private var support: [String: Bool] = [:]
    private var retryTask: Task<Void, Never>?
    private var backoff = 5.0
    private let file: URL

    init(file: URL? = nil, transport: Transport? = nil) {
        self.file = file ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HermesDraftMirror").appendingPathComponent("pending.json")
        self.transport = transport ?? .live
        if let data = try? Data(contentsOf: self.file), let saved = try? JSONDecoder().decode([String: Op].self, from: data) {
            ops = saved
        }
    }

    /// A stable random id for this app install. The bridge files this phone's drafts under it, so a new token
    /// (re-pairing, signing in again) still finds them. Kept in the Keychain, which survives reinstalling.
    static var installID: String {
        let key = "hm.draftInstallID"
        if let id = Keychain.read(key), id.count == 32 { return id }
        if let id = UserDefaults.standard.string(forKey: key), id.count == 32 { _ = Keychain.write(key, id); return id }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(id, forKey: key)
        _ = Keychain.write(key, id)
        return id
    }

    private static func key(_ server: URL, _ scope: String) -> String { ComposerDisk.key(for: server) + "|" + scope }

    func setSupported(_ on: Bool, server: URL) { support[ComposerDisk.key(for: server)] = on }

    /// The composer changed: push this draft once typing pauses.
    func save(server: URL, scope: String, text: String, pastes: [PastedText], attachments: [SendAttachment]) {
        let now = Date().timeIntervalSince1970
        let draft = Draft(text: text, pastes: pastes, attachments: attachments.filter(\.isUpload), edited: now)
        put(Op(server: server.absoluteString, scope: scope, draft: draft, before: now), delayed: true)
    }

    /// The draft was sent and confirmed, or discarded: remove the Mac's copy (anything edited up to now).
    func clear(server: URL, scope: String) {
        let now = Date().timeIntervalSince1970
        put(Op(server: server.absoluteString, scope: scope, draft: nil, before: now), delayed: false)
        persist()
    }

    /// The composer emptied because its words were just sent and the Mac hasn't confirmed them yet: send the
    /// pending copy now instead of waiting for the typing pause, and keep it on the Mac until the send is confirmed.
    func pushNow(server: URL, scope: String) {
        let k = Self.key(server, scope)
        guard let op = ops[k], op.draft != nil else { return }
        put(op, delayed: false)
    }

    /// A new chat got its id: its draft now lives under the chat's scope. `draft` is what the composer holds.
    func moved(server: URL, from: String, to: String, draft: Draft?) {
        let k = Self.key(server, from)
        timers.removeValue(forKey: k)?.cancel()
        let pending = ops.removeValue(forKey: k)?.draft
        if let copy = draft.flatMap({ $0.isEmpty ? nil : $0 }) ?? pending {
            put(Op(server: server.absoluteString, scope: to, draft: copy, before: copy.edited), delayed: false)
        }
        clear(server: server, scope: from)
    }

    /// True while a change for this chat is still on its way to the Mac.
    func isPending(server: URL, scope: String) -> Bool { ops[Self.key(server, scope)] != nil }

    private func put(_ op: Op, delayed: Bool) {
        guard let server = URL(string: op.server) else { return }
        let k = Self.key(server, op.scope)
        ops[k] = op
        timers.removeValue(forKey: k)?.cancel()
        let wait = delayed ? delay : .zero
        timers[k] = Task { [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard !Task.isCancelled else { return }
            await self?.push(k)
        }
    }

    /// The Mac's copy of a draft, when it has one and this phone has nothing newer on its way there.
    func fetch(server: URL, scope: String) async -> Draft? {
        let k = Self.key(server, scope)
        guard ops[k] == nil, await isSupported(server) == true else { return nil }
        guard let draft = try? await transport.get(server, scope), ops[k] == nil, !draft.isEmpty else { return nil }
        return draft
    }

    /// Send everything waiting now (leaving the foreground, coming back, network back, signed in).
    func flushAll() {
        for k in ops.keys {
            timers.removeValue(forKey: k)?.cancel()
            timers[k] = Task { [weak self] in await self?.push(k) }
        }
        persist()
    }

    /// Wait for every push started so far (tests, and the last moments before suspension).
    func settle() async {
        for task in Array(timers.values) { await task.value }
    }

    private func isSupported(_ server: URL) async -> Bool? {
        let gateway = ComposerDisk.key(for: server)
        if let known = support[gateway] { return known }
        let answer = await transport.supported(server)
        if let answer { support[gateway] = answer }
        return answer
    }

    private func push(_ k: String) async {
        timers.removeValue(forKey: k)
        guard let op = ops[k], let server = URL(string: op.server) else { return }
        switch await isSupported(server) {
        case false?:
            // This Mac's bridge keeps no backups: the phone's own copy is all there is, which is fine.
            if ops[k] == op { ops.removeValue(forKey: k); persist() }
            return
        case nil:
            scheduleRetry()
            return
        case true?:
            break
        }
        do {
            if let draft = op.draft { try await transport.put(server, op.scope, draft) }
            else { try await transport.delete(server, op.scope, op.before) }
            if ops[k] == op { ops.removeValue(forKey: k) }
            backoff = 5
            persist()
        } catch APIError.http(let code, _) where [400, 404, 405, 413].contains(code) {
            // The Mac can never take this one (too big, or an older bridge): keep the phone's copy only.
            if ops[k] == op { ops.removeValue(forKey: k); persist() }
        } catch {
            persist()
            scheduleRetry()
        }
    }

    private func scheduleRetry() {
        guard retryTask == nil else { return }
        let wait = backoff
        backoff = min(120, backoff * 2)
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            self?.retryTask = nil
            guard !Task.isCancelled else { return }
            self?.flushAll()
        }
    }

    /// Writes of `pending.json`, in order. A big draft (a large paste) is encoded and written here instead of on
    /// the main thread; small ones wait for it, so a later save never lands before an earlier one.
    private static let disk = DispatchQueue(label: "wtf.zayd.hermesmobile.draft-mirror", qos: .utility)
    private static let bigBytes = 64 * 1024

    private func persist() {
        let snapshot = ops, file = file
        let size = snapshot.values.reduce(0) { sum, op in
            sum + (op.draft.map { $0.text.utf8.count + $0.pastes.reduce(0) { $0 + $1.bytes } } ?? 0)
        }
        if size >= Self.bigBytes {
            Self.disk.async { Self.write(snapshot, to: file) }
        } else {
            Self.disk.sync { Self.write(snapshot, to: file) }
        }
    }

    /// Wait for queued writes of `pending.json` (tests).
    static func settleDisk() { disk.sync {} }

    private nonisolated static func write(_ ops: [String: Op], to file: URL) {
        let fm = FileManager.default
        if ops.isEmpty { try? fm.removeItem(at: file); return }
        var dir = file.deletingLastPathComponent()
        #if os(macOS)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        #else
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        #endif
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        guard let data = try? JSONEncoder().encode(ops) else { return }   // `ops` is the snapshot passed in
        #if os(macOS)
        try? data.write(to: file, options: .atomic)
        #else
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #endif
    }
}

extension DraftMirror.Transport {
    static let live = DraftMirror.Transport(
        put: { server, scope, draft in try await API.shared.putDraft(draft, scope: scope, server: server, install: DraftMirror.installID) },
        get: { server, scope in try await API.shared.getDraft(scope: scope, server: server, install: DraftMirror.installID) },
        delete: { server, scope, before in
            try await API.shared.deleteDraft(scope: scope, before: before, server: server, install: DraftMirror.installID)
        },
        supported: { server in
            let api = API.shared
            guard !DemoMode.isOn, let base = api.baseURL, ComposerDisk.key(for: base) == ComposerDisk.key(for: server) else { return nil }
            guard let caps = try? await api.capabilities() else { return nil }
            return caps.drafts
        })
}
