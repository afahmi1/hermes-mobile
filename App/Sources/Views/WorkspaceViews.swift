import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceRoute: Hashable {
    let scope: WorkspaceScope
    /// The section to open on: "context" (default), "chats" or "artifacts".
    var tab: String? = nil
}
struct WorkspaceChatRoute: Hashable { let ref: ChatRef; let scope: WorkspaceScope }

private enum WorkspaceTab: String, CaseIterable, Identifiable {
    case context = "Context", chats = "Chats", artifacts = "Artifacts"
    var id: String { rawValue }
}

/// Project workspace: persistent instructions + reference files, chats with an explicitly chosen bot,
/// and artifacts. Reached from a project in the Projects tab.
struct WorkspaceView: View {
    @Environment(AppModel.self) private var app
    let scope: WorkspaceScope
    private let originClient = API.shared
    @State private var model: WorkspaceProjectModel
    @State private var tab = WorkspaceTab.context
    @State private var importing = false
    @State private var newFile = false
    @State private var chatTitle = ""
    @State private var pendingDelete: WorkspaceFile?
    @State private var pendingUnlink: WorkspaceChat?

    init(scope: WorkspaceScope, tab: String? = nil) {
        self.scope = scope
        _model = State(initialValue: WorkspaceProjectModel(client: .live(project: scope.projectID)))
        _tab = State(initialValue: tab.flatMap { raw in WorkspaceTab.allCases.first { $0.rawValue.lowercased() == raw } } ?? .context)
    }

    @Environment(\.dynamicTypeSize) private var typeSize

    @ViewBuilder private var tabPicker: some View {
        if typeSize.isAccessibilitySize {
            Picker("Section", selection: $tab) {
                ForEach(WorkspaceTab.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.menu)
        } else {
            Picker("Section", selection: $tab) {
                ForEach(WorkspaceTab.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            tabPicker.padding([.horizontal, .top], HMDesign.gutter).padding(.bottom, HMDesign.small)
            content
        }
        .hmCanvas(tabEdge: .always)
        .navigationTitle(scope.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { newFile = true } label: { Label("New text file", systemImage: "square.and.pencil") }
                        .accessibilityIdentifier("ws.add.new")
                    Button { importing = true } label: { Label("Import from Files", systemImage: "square.and.arrow.down") }
                        .accessibilityIdentifier("ws.add.import")
                } label: { Label("Add", systemImage: "plus") }
                    .disabled(model.phase != .loaded || !model.canAddFile)
                    .accessibilityIdentifier("ws.add")
                    .accessibilityLabel("Add file")
            }
        }
        .sheet(isPresented: $newFile) {
            NewFileSheet(project: scope.projectID, existingCount: model.detail.files.count) { Task { await model.load() } }
        }
        .task { await model.load() }
        .onChange(of: model.phase) { _, p in if p == .failed(.signedOut), API.shared === originClient { app.sessionExpired() } }
        .alert("Workspace", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.notice ?? "") }
        .fileImporter(isPresented: $importing, allowedContentTypes: Self.importTypes) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try WorkspaceValidation.boundedRead(url)
                Task { await model.addFile(name: url.lastPathComponent, data: data) }
            } catch {
                model.notice = (error as? WorkspaceValidation.Problem)?.message ?? "That file couldn't be read."
            }
        }
        .confirmationDialog("Remove this reference file?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible, presenting: pendingDelete) { file in
            Button("Remove \(file.name)", role: .destructive) { Task { await model.deleteFile(file) } }
        }
        .confirmationDialog("Take this chat out of the project?", isPresented: Binding(get: { pendingUnlink != nil }, set: { if !$0 { pendingUnlink = nil } }),
                            titleVisibility: .visible, presenting: pendingUnlink) { chat in
            Button("Remove from \(scope.title)", role: .destructive) { Task { await model.unlink(chat) } }
        } message: { _ in
            Text("The chat stays in your chat list. Hermes won't add it to this project again.")
        }
    }

    private static let importTypes: [UTType] =
        [.plainText, .commaSeparatedText, .json] + [UTType(filenameExtension: "md")].compactMap { $0 }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .idle, .loading:
            ProgressView("Loading workspace…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let f):
            HMUnavailable(title: "Workspace unavailable", symbol: "exclamationmark.triangle", message: f.message) {
                Button("Try again") { Task { await model.load() } }.hmButton(.quiet, classic: .prominent)
            }
            .modifier(HMEmptyPage())
        case .loaded:
            switch tab {
            case .context: contextTab
            case .chats: chatsTab
            case .artifacts: artifactsTab
            }
        }
    }

    // MARK: context

    private var contextTab: some View {
        List {
            Section {
                if model.detail.supportsRules {
                    NavigationLink { RulesView(model: model) } label: {
                        VStack(alignment: .leading, spacing: HMDesign.micro) {
                            Text("Rules").font(HMDesign.rowTitle)
                            Text(model.detail.rules.isEmpty
                                 ? (model.detail.editable ? "No rules yet. Open to add the do's and don'ts." : "No rules yet.")
                                 : WorkspaceText.preview(model.detail.rules))
                                .font(.subheadline).foregroundStyle(HMDesign.text2).lineLimit(2)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    .accessibilityIdentifier("ws.rules")
                    .accessibilityHint("Opens the project rules")
                }
                NavigationLink { InstructionsView(model: model) } label: {
                    VStack(alignment: .leading, spacing: HMDesign.micro) {
                        Text("Instructions").font(HMDesign.rowTitle)
                        Text(model.detail.instructions.isEmpty
                             ? (model.detail.editable ? "No instructions yet. Open to add them." : "No instructions yet.")
                             : WorkspaceText.preview(model.detail.instructions))
                            .font(.subheadline).foregroundStyle(HMDesign.text2).lineLimit(2)
                    }
                    .accessibilityElement(children: .combine)
                }
                .accessibilityIdentifier("ws.instructions")
                .accessibilityHint("Opens the project instructions")
            } footer: {
                Text("Saved on your Mac. Sent to a bot only when you switch project context on for a message.").foregroundStyle(HMDesign.text2)
            }.hmRows()
            Section {
                if model.detail.files.isEmpty { Text(model.detail.editable ? "No files yet. Use Add to create or import one." : "No files yet.").foregroundStyle(HMDesign.text2) }
                ForEach(model.detail.files) { file in
                    NavigationLink {
                        WorkspaceFileView(file: file, project: scope.projectID) { Task { await model.load() } }
                    } label: {
                        LabeledContent {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)).font(HMDesign.metadata).foregroundStyle(HMDesign.text2)
                        } label: {
                            Label(file.name, systemImage: "doc.text")
                        }
                        .accessibilityElement(children: .combine)
                    }
                    .accessibilityIdentifier("ws.file.\(file.name)")
                    .accessibilityHint("Opens this file")
                    .swipeActions {
                        if model.detail.editable { Button("Remove", role: .destructive) { pendingDelete = file } }
                    }
                }
            } header: { HMHeader("Files (\(model.detail.files.count)/\(WorkspaceLimits.maxFiles))") } footer: {
                Text(".txt, .md, .csv or .json; UTF-8, up to 8192 bytes each.").foregroundStyle(HMDesign.text2)
            }.hmRows()
        }
        .refreshable { await model.load() }
    }

    // MARK: chats

    private var chatsTab: some View {
        let bots = model.selectableBots(app.bots)
        return List {
            Section {
                Picker("Bot", selection: Bindable(model).selectedBot) {
                    Text("Choose a bot").tag(String?.none)
                    ForEach(bots) { Text($0.name).tag(String?.some($0.id)) }
                }
                TextField("Title (optional)", text: $chatTitle)
                Button {
                    Task {
                        if let chat = await model.startChat(bots: app.bots, title: chatTitle), API.shared === originClient {
                            chatTitle = ""
                            open(chat)
                        }
                    }
                } label: { Label("Start chat", systemImage: "square.and.pencil") }
                    .disabled(model.selectedBot == nil)
            } header: { HMHeader("New chat") } footer: {
                Text(bots.isEmpty ? "No reachable bot is enabled for this project." : "Starting a chat opens a real session with the bot you choose.").foregroundStyle(HMDesign.text2)
            }.hmRows()
            Section(header: HMHeader("Chats")) {
                if model.detail.chats.isEmpty {
                    Text(bots.isEmpty ? "No chats yet." : "No chats yet. Choose a bot above to start one.")
                        .foregroundStyle(HMDesign.text2)
                }
                ForEach(model.detail.chats) { chat in
                    let usable = bots.contains { $0.id == chat.profile }
                    NavigationLink(value: WorkspaceChatRoute(ref: ChatRef(profile: chat.profile, sessionId: chat.sessionId), scope: scope)) {
                        VStack(alignment: .leading, spacing: HMDesign.micro) {
                            Text(chat.title?.nilIfEmpty ?? "Untitled chat").font(HMDesign.rowTitle)
                            Text(app.botName(chat.profile) + (usable ? "" : " (unavailable)")).font(HMDesign.metadata).foregroundStyle(HMDesign.text2)
                        }
                    }
                    .disabled(!usable)
                    .accessibilityHint(usable ? "Resumes this chat" : "This bot isn't available right now")
                    .swipeActions {
                        // Build 59: Hermes links chats on its own; this is the undo.
                        if model.detail.editable && model.detail.supportsRules {
                            Button("Remove", role: .destructive) { pendingUnlink = chat }
                        }
                    }
                }
            }.hmRows()
        }
    }

    private func open(_ chat: WorkspaceChat) {
        NotificationCenter.default.post(name: .workspaceOpenChat, object: WorkspaceChatRoute(
            ref: ChatRef(profile: chat.profile, sessionId: chat.sessionId), scope: scope))
    }

    // MARK: artifacts

    private var artifactsTab: some View {
        let bots = model.selectableBots(app.bots)
        return List {
            Section(header: HMHeader("This project")) {
                if model.detail.artifacts.isEmpty { Text("No artifacts yet. Files a bot makes in this project appear here.").foregroundStyle(HMDesign.text2) }
                ForEach(model.detail.artifacts) { a in
                    NavigationLink { ArtifactDetailView(artifact: a) } label: { ArtifactRow(artifact: a) }
                }
            }.hmRows()
            Section(header: HMHeader("Chat artifacts")) {
                if model.detail.chats.isEmpty { Text("No chats yet.").foregroundStyle(HMDesign.text2) }
                ForEach(model.detail.chats) { chat in
                    NavigationLink {
                        ArtifactListView(title: chat.title?.nilIfEmpty ?? "Chat", profile: chat.profile, session: chat.sessionId)
                    } label: { Text(chat.title?.nilIfEmpty ?? "Untitled chat") }
                }
            }.hmRows()
            Section {
                if bots.isEmpty { Text("No reachable bot is enabled for this project.").foregroundStyle(HMDesign.text2) }
                ForEach(bots) { bot in
                    NavigationLink { ArtifactListView(title: bot.name, profile: bot.id, session: nil, project: scope.projectID) } label: { Text(bot.name) }
                }
            } header: {
                HMHeader("Bot library")
            } footer: {
                Text("Files this bot made in this project only. Other projects' files are never shown here.").foregroundStyle(HMDesign.text2)
            }.hmRows()
        }
    }
}

extension Notification.Name {
    /// Posted by the workspace screen when a chat was just started, so the Projects stack can push it.
    static let workspaceOpenChat = Notification.Name("hermes.workspace.openChat")
}

private struct ArtifactRow: View {
    let artifact: WorkspaceArtifact
    var body: some View {
        VStack(alignment: .leading, spacing: HMDesign.micro) {
            Text(artifact.name).font(HMDesign.rowTitle).lineLimit(2)
            Text(ByteCountFormatter.string(fromByteCount: Int64(artifact.size), countStyle: .file)).font(HMDesign.metadata).foregroundStyle(HMDesign.text2)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ArtifactListView: View {
    @Environment(AppModel.self) private var app
    let title: String
    let profile: String
    let session: String?
    var project: String? = nil
    @State private var items: [WorkspaceArtifact]?
    @State private var failure: WorkspacesFailure?

    var body: some View {
        List {
            if let failure {
                VStack(alignment: .leading, spacing: HMDesign.small) {
                    Label(failure.message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(HMDesign.text2)
                    Button("Try again") { Task { await load() } }.hmTouchTarget()
                }
            } else if let items {
                if items.isEmpty { Text("No artifacts yet.").foregroundStyle(HMDesign.text2) }
                ForEach(items) { a in NavigationLink { ArtifactDetailView(artifact: a) } label: { ArtifactRow(artifact: a) } }
            } else {
                HStack { Spacer(); ProgressView("Loading artifacts…"); Spacer() }.listRowBackground(Color.clear)
            }
        }
        .hmCanvas(tabEdge: .always)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        let account = app.inboxAccount
        do {
            items = try await API.shared.workspaceArtifacts(profile: profile, session: session, project: project)
            failure = nil
        } catch {
            if Task.isCancelled { return }
            let f = error as? WorkspacesFailure ?? .network
            failure = f
            if f == .signedOut, account == app.inboxAccount { app.sessionExpired() }
        }
    }
}

struct ArtifactDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    static var writableContentTypes: [UTType] { [.data] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

/// Downloads on demand (max 8 MiB). Text types show literally; everything else is exported, not rendered.
struct ArtifactDetailView: View {
    @Environment(AppModel.self) private var app
    let artifact: WorkspaceArtifact
    @State private var download: WorkspaceDownload?
    @State private var failure: WorkspacesFailure?
    @State private var loading = false
    @State private var exporting = false

    var body: some View {
        List {
            Section {
                LabeledContent("Name", value: artifact.name)
                LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: Int64(artifact.size), countStyle: .file))
                if let m = artifact.mime { LabeledContent("Type", value: m) }
            }.hmRows()
            Section {
                if let d = download {
                    if case .text(let s) = ArtifactPreview.make(data: d.data, mime: artifact.mime) {
                        Text(verbatim: s).font(.footnote.monospaced()).textSelection(.enabled)
                    } else {
                        Text("No preview for this type. Save it to open in another app.").foregroundStyle(HMDesign.text2)
                    }
                    Button { exporting = true } label: { Label("Save to Files", systemImage: "square.and.arrow.down") }
                } else if loading {
                    ProgressView()
                } else {
                    Button { Task { await fetch() } } label: { Label("Download", systemImage: "arrow.down.circle") }
                        .disabled(artifact.size > WorkspaceLimits.artifactDownloadBytes)
                }
                if let failure { Label(failure.message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(HMDesign.danger).font(.footnote) }
                if artifact.size > WorkspaceLimits.artifactDownloadBytes {
                    Text(WorkspacesFailure.tooLarge.message).font(.footnote).foregroundStyle(HMDesign.text2)
                }
            }.hmRows()
        }
        .hmCanvas(tabEdge: .always)
        .navigationTitle(artifact.name)
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(isPresented: $exporting, document: ArtifactDocument(data: download?.data ?? Data()),
                      contentType: .data, defaultFilename: download?.filename ?? artifact.name) { _ in }
    }

    private func fetch() async {
        let account = app.inboxAccount
        loading = true; failure = nil
        defer { loading = false }
        do { download = try await API.shared.workspaceFile(id: artifact.id, fallbackName: artifact.name) }
        catch {
            if Task.isCancelled { return }
            let f = error as? WorkspacesFailure ?? .network
            failure = f
            if f == .signedOut, account == app.inboxAccount { app.sessionExpired() }
        }
    }
}
