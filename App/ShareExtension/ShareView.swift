import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Prometheus's amber accent (the app's AccentColor), light and dark.
private let accent = Color(UIColor { $0.userInterfaceStyle == .dark
    ? UIColor(red: 0.961, green: 0.725, blue: 0.259, alpha: 1)
    : UIColor(red: 0.557, green: 0.322, blue: 0, alpha: 1) })

@MainActor @Observable
final class ShareModel {
    enum Phase: Equatable {
        case choosing
        case preparing(done: Int, total: Int, fraction: Double)
        case failed(String)
    }

    let providers: [NSItemProvider]
    let previews: [ShareLoader.Preview]
    let store = SharedInbox.store
    var directory: ShareDirectory?
    var server: String?
    var query = ""
    var message = ""
    var selection: ShareTarget?
    var phase = Phase.choosing
    var duplicate: ShareStore.Recent?
    var openAfter: Bool {
        didSet { UserDefaults(suiteName: SharedInbox.groupID)?.set(!openAfter, forKey: "share.stayHere") }
    }
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var staging: URL?
    @ObservationIgnored var finish: () -> Void = {}
    @ObservationIgnored var cancel: () -> Void = {}
    @ObservationIgnored var openApp: (URL) -> Bool = { _ in false }

    init(providers: [NSItemProvider]) {
        self.providers = providers
        previews = ShareLoader.previews(providers)
        openAfter = !(UserDefaults(suiteName: SharedInbox.groupID)?.bool(forKey: "share.stayHere") ?? false)
        directory = store?.readDirectory()
        server = directory?.current ?? directory?.accounts.first?.server
        #if DEBUG
        // Screenshot QA in the simulator: `HMShareSelectFirst=1` picks the first chat.
        if ProcessInfo.processInfo.environment["HMShareSelectFirst"] == "1", let chat = account?.chats.first {
            selection = ShareTarget(profile: chat.profile, session: chat.session, title: chat.title)
        }
        #endif
        Task {
            let words = await ShareLoader.words(providers)
            if !words.isEmpty, message.isEmpty { message = words.joined(separator: "\n") }
        }
    }

    var account: ShareDirectory.Account? { directory?.accounts.first { $0.server == server } }
    var signedOut: Bool { directory?.accounts.isEmpty ?? true }
    var fileCount: Int { previews.filter { $0.symbol != "link" && $0.symbol != "text.alignleft" }.count }
    var chats: [ShareDirectory.Chat] {
        guard let account else { return [] }
        return ShareDirectory.filter(account.chats, bots: account.bots, query: query)
    }
    var bots: [ShareDirectory.Bot] {
        guard let account else { return [] }
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? account.bots : account.bots.filter { $0.name.range(of: q, options: .caseInsensitive) != nil }
    }
    func botName(_ id: String) -> String { account?.bots.first { $0.id == id }?.name ?? id }
    var canSend: Bool {
        selection != nil && phase == .choosing && (fileCount > 0 || !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// The manifest as it would be written now (files known only after copying).
    private func manifest(id: UUID, items: [ShareManifest.Item]) -> ShareManifest? {
        guard let server, let selection else { return nil }
        return ShareManifest(id: id, created: Date(), server: server, serverName: account?.name, target: selection,
                             text: message.trimmingCharacters(in: .whitespacesAndNewlines), items: items)
    }

    func send(confirmedDuplicate: Bool = false) {
        guard canSend, let store else { return }
        phase = .preparing(done: 0, total: max(1, fileCount), fraction: 0)
        work = Task {
            do {
                let (id, folder, files) = try store.begin()
                staging = folder
                let items = try await ShareLoader.load(providers, into: files) { [weak self] done, total, fraction in
                    guard let self, case .preparing = self.phase else { return }
                    self.phase = .preparing(done: done, total: max(1, total), fraction: fraction)
                }
                try Task.checkCancellation()
                guard let manifest = manifest(id: id, items: items) else { throw CocoaError(.fileWriteUnknown) }
                if !confirmedDuplicate, let seen = store.duplicate(of: manifest) {
                    store.abandon(folder)
                    staging = nil
                    phase = .choosing
                    duplicate = seen
                    return
                }
                try store.commit(manifest, staging: folder)
                staging = nil
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                if openAfter { _ = openApp(URL(string: "prometheus://share/" + id.uuidString)!) }
                finish()
            } catch is CancellationError {
                if let staging { store.abandon(staging) }
                staging = nil
            } catch {
                if let staging { store.abandon(staging) }
                staging = nil
                phase = .failed(error.localizedDescription)
            }
        }
    }

    func stop() {
        work?.cancel()
        if let staging, let store { store.abandon(staging) }
        staging = nil
        cancel()
    }

    func openPrometheus() {
        _ = openApp(URL(string: "prometheus://open")!)
        cancel()
    }
}

struct ShareView: View {
    @Bindable var model: ShareModel
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Prometheus")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.stop() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Send") { model.send() }
                            .fontWeight(.semibold)
                            .disabled(!model.canSend)
                    }
                }
        }
        .tint(accent)
        .alert("Already shared", isPresented: Binding(get: { model.duplicate != nil }, set: { if !$0 { model.duplicate = nil } })) {
            Button("Send Again") { model.duplicate = nil; model.send(confirmedDuplicate: true) }
            Button("Cancel", role: .cancel) { model.duplicate = nil }
        } message: {
            Text("You sent this to \(model.duplicate?.title ?? "this chat") a few minutes ago.")
        }
    }

    @ViewBuilder private var content: some View {
        if model.store == nil {
            notice("Sharing isn’t set up", "This copy of Prometheus can’t share files with the app.", symbol: "exclamationmark.triangle", action: nil)
        } else if model.signedOut {
            notice("Sign in to Prometheus", "Open Prometheus and connect to your Mac once. Your chats then show here.",
                   symbol: "person.crop.circle.badge.exclamationmark", action: ("Open Prometheus", model.openPrometheus))
        } else {
            switch model.phase {
            case .preparing(let done, let total, let fraction):
                VStack(spacing: 14) {
                    ProgressView(value: (Double(done) + fraction) / Double(total))
                        .frame(maxWidth: 240)
                    Text(total > 1 ? "Preparing \(min(done + 1, total)) of \(total)…" : "Preparing…")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let reason):
                notice("Couldn’t prepare this", reason, symbol: "exclamationmark.triangle", action: ("Try Again", { model.phase = .choosing }))
            case .choosing:
                picker
            }
        }
    }

    private var picker: some View {
        List {
            Section {
                if !model.previews.isEmpty { attachments }
                TextField("Add a message", text: $model.message, axis: .vertical)
                    .lineLimit(1...5)
                    .focused($typing)
            }
            if let accounts = model.directory?.accounts, accounts.count > 1 {
                Section {
                    Picker("Mac", selection: $model.server) {
                        ForEach(accounts, id: \.server) { Text($0.name).tag(Optional($0.server)) }
                    }
                    .onChange(of: model.server) { _, _ in model.selection = nil }
                }
            }
            if !model.bots.isEmpty {
                // One row of bots: a long bot list never pushes the chats off screen.
                Section(model.chats.isEmpty && model.query.isEmpty ? "Start a chat" : "New chat") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(model.bots, id: \.id) { bot in botChip(bot) }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            Section("Recent chats") {
                if model.chats.isEmpty {
                    Text(model.query.isEmpty ? "No chats yet. Open Prometheus once to list them here." : "No chats match.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.chats, id: \.self) { chat in
                    row(ShareTarget(profile: chat.profile, session: chat.session, title: chat.title),
                        title: chat.title, detail: detail(chat), symbol: nil)
                }
            }
            Section {
                Toggle("Open Prometheus after sending", isOn: $model.openAfter)
            } footer: {
                Text(model.openAfter ? "Prometheus opens to the chat and sends right away."
                                     : "It sends the next time you open Prometheus.")
            }
        }
        .searchable(text: $model.query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search chats")
        .scrollDismissesKeyboard(.interactively)
    }

    private var attachments: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(model.previews) { p in
                    Label(p.name, systemImage: p.symbol)
                        .font(.footnote)
                        .lineLimit(1)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.quaternary, in: Capsule())
                        .frame(maxWidth: 200)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(model.previews.count) item\(model.previews.count == 1 ? "" : "s") to send")
    }

    private func botChip(_ bot: ShareDirectory.Bot) -> some View {
        let target = ShareTarget(profile: bot.id, session: nil, title: "New chat with " + bot.name)
        let chosen = model.selection == target
        return Button {
            model.selection = chosen ? nil : target
            typing = false
        } label: {
            Label(bot.name, systemImage: chosen ? "checkmark.circle.fill" : "plus.bubble")
                .font(.subheadline)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .foregroundStyle(chosen ? Color.white : Color.primary)
                .background(chosen ? AnyShapeStyle(accent) : AnyShapeStyle(.quaternary), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New chat with \(bot.name)")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func detail(_ chat: ShareDirectory.Chat) -> String {
        var parts = [model.botName(chat.profile)]
        if let t = chat.lastActive, t > 0 {
            parts.append(Date(timeIntervalSince1970: t).formatted(.relative(presentation: .named)))
        }
        return parts.joined(separator: " · ")
    }

    private func row(_ target: ShareTarget, title: String, detail: String?, symbol: String?) -> some View {
        let chosen = model.selection == target
        return Button {
            model.selection = chosen ? nil : target
            typing = false
        } label: {
            HStack(spacing: 12) {
                if let symbol { Image(systemName: symbol).foregroundStyle(accent).frame(width: 24) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary).lineLimit(1)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 8)
                if chosen { Image(systemName: "checkmark.circle.fill").foregroundStyle(accent).font(.title3) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func notice(_ title: String, _ text: String, symbol: String, action: (String, () -> Void)?) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 40)).foregroundStyle(accent)
            Text(title).font(.headline)
            Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let action { Button(action.0, action: action.1).buttonStyle(.borderedProminent).padding(.top, 4) }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
