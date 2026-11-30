import Foundation

/// The app's half of the Share extension hand-off (see `SharedInbox`): it tells the extension which chats exist,
/// and takes what was shared into each chat's outbox, where the usual delivery guarantees apply (saved on this
/// phone first, same id on every retry, resumable upload for big files).
extension AppModel {
    /// The extension can only list chats the app has seen. Written when the app leaves the foreground, after the
    /// bots load and on every sign-in change. Debug demo runs publish their fixtures; sample mode never does.
    func publishShareDirectory() {
        guard let store = SharedInbox.store else { return }
        #if !DEBUG
        if DemoMode.isOn { return }
        #endif
        let server = signedIn ? API.shared.baseURL?.absoluteString : nil
        var account: ShareDirectory.Account?
        if let server, let prefix = inboxAccount.map({ $0 + "|" }) {
            var seen = Set<String>()
            var chats: [ShareDirectory.Chat] = []
            let sessions = inboxes.filter { $0.key.hasPrefix(prefix) }.flatMap(\.value.sessions)
                .sorted { ($0.lastActive ?? $0.startedAt ?? 0) > ($1.lastActive ?? $1.startedAt ?? 0) }
            for s in sessions where s.archived != true && seen.insert(s.profile + "/" + s.id).inserted {
                let title = (s.title?.isEmpty == false ? s.title : nil) ?? s.preview.map { String($0.prefix(80)) } ?? "Untitled chat"
                chats.append(ShareDirectory.Chat(profile: s.profile, session: s.id, title: title, lastActive: s.lastActive ?? s.startedAt))
            }
            account = ShareDirectory.Account(server: server, name: ShareDirectory.name(for: server),
                                             bots: bots.map { ShareDirectory.Bot(id: $0.id, name: $0.name) },
                                             chats: chats, savedAt: Date())
        }
        let saved = savedGateways.map(\.absoluteString)
        Task.detached(priority: .utility) {
            let next = (store.readDirectory() ?? ShareDirectory()).updated(current: account, saved: saved)
            try? store.writeDirectory(next)
        }
    }

    /// Take every share waiting for the gateway signed in now. `focus`: the share the person just sent from the
    /// extension (`prometheus://share/<id>`); its chat opens, switching to its gateway if that is saved here.
    /// Calls queue behind each other, so a launch and the link that caused it never take the same share twice.
    func takeShares(focus: UUID? = nil) async {
        // Chained, never polled: awaiting a finished task returns at once, so a wait loop would spin the main actor.
        let previous = ShareIntakeState.running
        let task = Task { await previous?.value; await takeSharesNow(focus: focus) }
        ShareIntakeState.running = task
        await task.value
        if ShareIntakeState.running == task { ShareIntakeState.running = nil }
    }

    private func takeSharesNow(focus: UUID?) async {
        guard let store = SharedInbox.store else { return }
        #if !DEBUG
        if DemoMode.isOn { return }
        #endif
        if let focus, let wanted = store.pending().first(where: { $0.manifest.id == focus })?.manifest,
           wanted.server != API.shared.baseURL?.absoluteString,
           let url = URL(string: wanted.server), savedGateways.contains(url) {
            try? switchGateway(url)
        }
        guard signedIn, let server = API.shared.baseURL?.absoluteString else { return }
        let session = gatewaySession
        await store.drain(server: server) { manifest, files in
            // The person switched gateways while this ran: the rest wait for theirs.
            guard session == self.gatewaySession, self.signedIn else { return .keep }
            let outcome = await self.deliver(manifest, files: files)
            if case .delivered = outcome.result, let ref = outcome.ref { ShareIntakeState.delivered[manifest.id] = ref }
            return outcome.result
        }
        // Taken by this call or an earlier one (the launch beat the link): open its chat either way.
        if let focus, let ref = ShareIntakeState.delivered[focus], session == gatewaySession {
            inboxPath = [ChatRef(profile: ref.profile, sessionId: ref.sessionId)]
        }
    }

    /// One share into its chat. Files are cloned into the upload folder (same volume: no second copy on disk); the
    /// share folder keeps the originals until the outbox has the message.
    private func deliver(_ manifest: ShareManifest, files: URL) async -> (result: ShareStore.Outcome, ref: ChatRef?) {
        let caps = try? await API.shared.mediaCapabilities(profile: manifest.target.profile)
        var attachments: [SendAttachment] = []
        for item in manifest.items {
            let url = files.appendingPathComponent(item.file)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            if let a = try? await Task.detached(priority: .userInitiated, operation: {
                try UploadFiles.adopt(url, filename: item.file, mime: item.mime, move: false)
            }).value { attachments.append(a) }
        }
        let lost = manifest.items.count - attachments.count
        let groups = SharedInbox.plan(manifest.items.filter { item in attachments.contains { $0.filename == item.file } },
                                      images: max(1, caps?.nativeImages ?? 10))
        var text = manifest.text
        if lost > 0 { text += (text.isEmpty ? "" : "\n\n") + "(\(lost) shared file\(lost == 1 ? "" : "s") couldn't be read on the phone.)" }
        // Nothing left to send (every file vanished and no words): nothing to keep either.
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty { return (.delivered, nil) }
        var target = manifest.target
        if target.session == nil {
            // A new chat. The share's id is the creation request id, so a retry after a crash or a lost answer gets
            // the same chat back from the bridge instead of a second empty one.
            guard let sid = try? await API.shared.createSession(profile: target.profile, draftID: manifest.id) else {
                UploadFiles.discard(attachments)
                return (.keep, nil)   // the Mac isn't reachable: the share waits, nothing is lost
            }
            target.session = sid
            // Written down before anything is queued, so every later attempt goes to this chat.
            if let store = SharedInbox.store, let folder = store.pending().first(where: { $0.manifest.id == manifest.id })?.folder {
                var moved = manifest
                moved.target = target
                try? store.update(moved, in: folder)
            }
        }
        guard let session = target.session else { return (.keep, nil) }
        let ref = ChatRef(profile: target.profile, sessionId: session)
        let chat = chat(for: ref)
        await chat.prepareOutbox()
        for (n, group) in (groups.isEmpty ? [[]] : groups).enumerated() {
            let id = SharedInbox.messageID(manifest.id, n)
            // Taken before (the app was killed before the share folder went): it is already in the outbox.
            if chat.outgoing.contains(where: { $0.id == id }) { continue }
            let words = SharedInbox.words(text, message: n, of: max(1, groups.count))
            guard await chat.enqueue(words, mode: "queue", attachments: group.map { attachments[$0] }, id: id) else {
                UploadFiles.discard(attachments, keeping: UploadFiles.names(chat.outgoing.flatMap { $0.attachments ?? [] }))
                return (target == manifest.target ? .keep : .retarget(target), ref)
            }
        }
        return (.delivered, ref)
    }
}

@MainActor
enum ShareIntakeState {
    static var running: Task<Void, Never>?
    /// Shares taken this launch and the chat each went to.
    static var delivered: [UUID: ChatRef] = [:]
}
