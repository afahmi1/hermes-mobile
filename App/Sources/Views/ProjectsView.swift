import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ProjectsView: View {
    private struct Selection: Hashable { let id: Project.ID }

    @Environment(AppModel.self) private var app
    private let originClient: API
    @State private var model: ProjectsModel
    @State private var path = NavigationPath()
    @State private var workspaces: WorkspaceIndexModel
    @State private var pendingAutoProject: String?
    @State private var autoProjectError: String?
    /// What Hermes filled in, for a project just made from a chat (shown once when it opens).
    @State private var justMade: [String: MadeProject] = [:]
    @State private var fromChat = false
    @State private var canMakeFromChat = false
    /// Projects Hermes grew since he last opened them on this phone.
    @State private var unseen: Set<String> = []

    init() {
        // Bind both loaders to the client that is current when this view is created.
        let api = API.shared
        originClient = api
        _model = State(initialValue: ProjectsModel(fetch: { try await api.projects() }))
        _workspaces = State(initialValue: WorkspaceIndexModel(fetch: { try await api.workspaceIndex() }))
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
                .hmCanvas(tabEdge: .always)
                .navigationTitle("Projects")
                .modifier(ManageProjectsToolbar(reload: { await model.load() },  // build5 manage hook
                                                fromChat: canMakeFromChat ? { fromChat = true } as () -> Void : nil))
                .navigationDestination(for: Selection.self) { selection in
                    if case .loaded(let snapshot) = model.state,
                       let project = snapshot.projects.first(where: { $0.id == selection.id }) {
                        ProjectDetailView(project: project, snapshot: snapshot, workspaces: workspaces, made: justMade[project.id])
                    } else {
                        HMUnavailable(title: "Project unavailable", symbol: PrometheusIcon.folder.symbol)
                            .padding(.horizontal, HMDesign.gutter)
                    }
                }
                .navigationDestination(for: Bot.self) { BotDetailView(bot: $0) }
                .navigationDestination(for: ChatRef.self) { ChatView(ref: $0) }
                .navigationDestination(for: WorkspaceRoute.self) { WorkspaceView(scope: $0.scope, tab: $0.tab) }
                .navigationDestination(for: WorkspaceChatRoute.self) { ChatView(ref: $0.ref, projectScope: $0.scope) }
                .onReceive(NotificationCenter.default.publisher(for: .workspaceOpenChat)) { note in
                    if let route = note.object as? WorkspaceChatRoute { path.append(route) }
                }
                .onReceive(NotificationCenter.default.publisher(for: .openAutoProject)) { note in
                    guard let open = note.object as? AutoProjectOpen else { return }
                    if let made = open.made { justMade[open.id] = made }
                    Task {
                        await workspaces.load()  // a project made just now has a workspace the index didn't list yet
                        await openAutoProject(open.id)
                    }
                }
        }
        .sheet(isPresented: $fromChat) {
            NewProjectFromChatView(profiles: Set(workspaces.index?.profiles ?? []).union(["default"]))
        }
        .task { await model.load() }
        .task { await workspaces.load() }  // separate from the catalog: its failure never hides it
        .task {
            canMakeFromChat = (try? await originClient.capabilities())?.autoProjects ?? false
            #if DEBUG
            if DemoMode.isOn, UserDefaults.standard.bool(forKey: "HMOpenNewFromChat") { fromChat = true }  // screenshot QA
            #endif
        }
        .onChange(of: path.count) { _, depth in
            guard depth == 0 else { return }
            justMade.removeAll()  // the note about what Hermes filled in shows once
            refreshUnseen()
        }
        .onReceive(NotificationCenter.default.publisher(for: .manageChanged)) { _ in Task { await model.load() } }
        .onChange(of: model.state) { _, state in
            if state == .failed(.signedOut), API.shared === originClient { app.sessionExpired() }
            if case .loaded = state, let id = pendingAutoProject {
                pendingAutoProject = nil
                path.append(Selection(id: id))
            }
            if case .loaded = state { refreshUnseen() }
            #if DEBUG
            if case .loaded = state, DemoMode.isOn, let id = UserDefaults.standard.string(forKey: "HMOpenProject"), path.isEmpty {
                path.append(Selection(id: id))  // screenshot QA: `-HMOpenProject <id>` (and `-HMOpenWorkspace context|chats`)
                if let tab = UserDefaults.standard.string(forKey: "HMOpenWorkspace"),
                   case .loaded(let snapshot) = state, let p = snapshot.projects.first(where: { $0.id == id }) {
                    path.append(WorkspaceRoute(scope: WorkspaceScope(projectID: p.id, title: p.title), tab: tab))
                }
            }
            #endif
        }
        .alert("Couldn't update this project", isPresented: Binding(get: { autoProjectError != nil }, set: { if !$0 { autoProjectError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(autoProjectError ?? "") }
    }

    private func refreshUnseen() {
        guard case .loaded(let snapshot) = model.state else { return }
        let account = originClient.accountID
        unseen = Set(snapshot.projects.filter { ProjectSeen.isUnseen($0.updated, project: $0.id, account: account) }.map(\.id))
    }

    /// A chat just became a project: make sure it's in the list, then open it.
    private func openAutoProject(_ id: String) async {
        if case .loaded(let snapshot) = model.state, snapshot.projects.contains(where: { $0.id == id }) {
            path.append(Selection(id: id))
            return
        }
        pendingAutoProject = id
        await model.load()
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .idle, .loading:
            ScrollView {
                HMLoadingRows(label: "Loading projects", rows: 4, disc: false).padding(.top, HMDesign.small)
            }
            .scrollDisabled(true)
        case .notConfigured:
            panel("Projects aren't set up", "folder.badge.questionmark",
                  "Your Mac's bridge doesn't list projects yet. Update it (Bridge/install.sh), then make projects in the Hermes desktop app's Projects view.") {
                Button("Check again") { Task { await model.load() } }.hmButton(.quiet, classic: .bordered)
            }
        case .empty:
            panel("No projects yet", PrometheusIcon.folder.symbol, canMakeFromChat
                  ? "Let Hermes make one from a chat, or make one in the Hermes desktop app's Projects view. Hermes also makes them on its own when you keep coming back to the same work."
                  : "Make a project in the Hermes desktop app's Projects view, give it a folder, then check again. Chats you run in that folder show up under it here.") {
                if canMakeFromChat {
                    Button("New project from a chat") { fromChat = true }.hmButton(.primary, classic: .prominent)
                }
                Button("Check again") { Task { await model.load() } }.hmButton(.quiet, classic: .bordered)
            }
        case .failed(let failure):
            panel(failure.title, failure.isUpgrade ? "arrow.down.app" : "exclamationmark.triangle", failure.message) {
                Button("Try again") { Task { await model.load() } }.hmButton(.quiet, classic: .bordered)
            }
        case .loaded(let snapshot):
            let filtered = snapshot.filtered(model.query)
            // Projects Hermes just made go to the top, spotted first, so a new one is never buried.
            let shown = filtered.sorted { a, b in
                let ar = a.auto?.isSpotted == true ? 0 : (a.auto != nil ? 1 : 2)
                let br = b.auto?.isSpotted == true ? 0 : (b.auto != nil ? 1 : 2)
                return ar != br ? ar < br : a.title < b.title
            }
            List {
                if HMTheme.isThermocline {
                    // Its own section: sharing one with the projects squared off the top of their card.
                    Section {
                        HMSearchField(prompt: "Search projects", query: Bindable(model).query)
                            .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
                    }
                }
                ForEach(shown) { project in
                    NavigationLink(value: Selection(id: project.id)) {
                        ProjectRow(project: project, bots: app.bots, updated: unseen.contains(project.id))
                    }
                }.hmRows()
            }
            .modifier(CompactSections())
            .overlay {
                if shown.isEmpty {
                    if HMTheme.isThermocline {
                        HMUnavailable(title: "No results.", symbol: "magnifyingglass",
                                      message: "Nothing matches “\(model.query)”. Check the spelling or try another word.")
                            .padding(.horizontal, HMDesign.gutter)
                            .padding(.top, 72)  // under the search field
                            .frame(maxHeight: .infinity, alignment: .top)
                            .allowsHitTesting(false)
                    } else {
                        ContentUnavailableView.search(text: model.query)
                    }
                }
            }
            .hmSearchable(Bindable(model).query, prompt: "Search projects")
            .refreshable { await model.load() }
        }
    }

    private func panel(_ title: String, _ symbol: String, _ message: String) -> some View {
        panel(title, symbol, message) { EmptyView() }
    }

    private func panel<Actions: View>(_ title: String, _ symbol: String, _ message: String,
                                      @ViewBuilder actions: () -> Actions) -> some View {
        ScrollView {
            HMUnavailable(title: title, symbol: symbol, message: message) { actions() }
                .padding(.horizontal, HMTheme.isThermocline ? HMDesign.gutter : 0)
                .frame(maxWidth: .infinity, minHeight: HMTheme.isThermocline ? nil : 360)
        }
        .refreshable { await model.load() }
    }
}

/// The search field sits close above the projects in Thermocline. Classic searches from the navigation bar.
private struct CompactSections: ViewModifier {
    func body(content: Content) -> some View {
        if HMTheme.isThermocline { content.listSectionSpacing(.compact) } else { content }
    }
}

struct ProjectRow: View {
    let project: Project
    let bots: [Bot]
    /// Hermes grew this project since he last opened it (Build 59).
    var updated = false
    @Environment(\.dynamicTypeSize) private var typeSize

    /// One marker at most: a new suggestion first, then news, then where it came from.
    private var badge: (text: String, symbol: String)? {
        if let auto = project.auto, auto.isSpotted { return ("Spotted by Hermes", PrometheusIcon.spark.symbol) }
        if updated { return ("Updated by Hermes", "arrow.triangle.2.circlepath") }
        if project.auto != nil { return ("Made by Hermes", "wand.and.stars") }
        return nil
    }

    var body: some View {
        let large = typeSize.isAccessibilitySize
        // At accessibility sizes the marker goes under the title instead of being cut to "Spot…" beside it.
        let head = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: HMDesign.micro)) : AnyLayout(HStackLayout(spacing: HMDesign.small))
        VStack(alignment: .leading, spacing: HMDesign.micro) {
            head {
                Text(project.title).font(HMDesign.rowTitle).foregroundStyle(HMDesign.ink)
                if let badge {
                    // Words only at accessibility sizes, so a wrapped marker reads as one block under the title.
                    Label { Text(badge.text) } icon: { if !large { HMIcon(badge.symbol, relativeTo: .footnote) } }
                        .hmIconLabel(HMDesign.accent)
                        .font(HMDesign.data.weight(.semibold))
                        .foregroundStyle(HMDesign.accent)
                        .lineLimit(large ? 2 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(badge.text)
                }
            }
            if let summary = project.summary, !summary.isEmpty {
                Text(summary).font(.subheadline).foregroundStyle(HMDesign.text2).lineLimit(large ? 6 : 2)
            }
            if let hermes = project.hermes {
                Label(hermes.line, icon: .folder, relativeTo: .footnote)
                    .hmIconLabel(HMDesign.text3)
                    .font(HMDesign.data).foregroundStyle(HMTheme.isThermocline ? HMDesign.text3 : HMDesign.text2).lineLimit(1)
            } else {
                Label { Text(botLine) } icon: { HMIcon(project.botIds.isEmpty ? "person.crop.circle.badge.questionmark" : PrometheusIcon.bots.symbol, relativeTo: .footnote) }
                    .hmIconLabel(HMDesign.text3)
                    .font(HMDesign.data).foregroundStyle(HMTheme.isThermocline ? HMDesign.text3 : HMDesign.text2).lineLimit(2)
            }
        }
        // Every hairline starts under the title, not under the bot icon's label.
        .modifier(HMSeparatorAtText())
        // The List sizes rows from an estimate; at large text that estimate clipped the summary's last line.
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, HMDesign.micro)
        .accessibilityElement(children: .combine)
    }

    private var botLine: String {
        guard !project.botIds.isEmpty else { return "No bot assigned" }
        return ProjectsSnapshot.botLinks(ids: project.botIds, bots: bots).map(\.displayName).joined(separator: ", ")
    }
}

struct ProjectDetailView: View {
    @Environment(AppModel.self) private var app
    let project: Project
    let snapshot: ProjectsSnapshot
    var workspaces: WorkspaceIndexModel
    @State private var assignment: WorkspaceAssignmentModel
    /// The workspace itself (rules, instructions, files, chats), so the screen shows what's in the project.
    @State private var contents: WorkspaceProjectModel
    @State private var autoBusy = false
    @State private var autoError: String?
    /// What Hermes changed since he last opened it, captured once when the screen opens.
    @State private var growth: ProjectGrowthMark?
    /// A project just made from a chat: what Hermes filled in.
    let made: MadeProject?

    init(project: Project, snapshot: ProjectsSnapshot, workspaces: WorkspaceIndexModel, made: MadeProject? = nil) {
        self.project = project; self.snapshot = snapshot; self.workspaces = workspaces; self.made = made
        _assignment = State(initialValue: WorkspaceAssignmentModel(client: .live(project: project.id)))
        _contents = State(initialValue: WorkspaceProjectModel(client: .live(project: project.id)))
    }

    var body: some View {
        let refs = snapshot.references(for: project)
        let hasWorkspace = workspaces.isEnabled(project.id)
        List {
            if let summary = project.summary, !summary.isEmpty {
                Section { Text(summary) }.hmRows()
            }
            if let made {
                ProjectNewsSection(title: made.headline, symbol: "wand.and.stars", line: made.line)
            } else if let growth {
                ProjectNewsSection(title: "Updated by Hermes", symbol: "arrow.triangle.2.circlepath", line: growth.line + ".",
                                   at: Date(timeIntervalSince1970: growth.at))
            }
            if let auto = project.auto, auto.isSpotted {
                // The linked-chat count shows once: in the card, unless the project's chats are listed below.
                SpottedProjectSection(auto: auto, busy: autoBusy, keep: { Task { await autoAction("keep") } },
                                      dismiss: { Task { await autoAction("dismiss") } },
                                      showChats: !(hasWorkspace && contents.phase == .loaded && !contents.detail.chats.isEmpty))
            }
            if project.hermes != nil {
                HermesProjectSection(project: project)
            }
            if hasWorkspace {
                Section {
                    ProjectContentsRows(model: contents, scope: WorkspaceScope(projectID: project.id, title: project.title))
                    NavigationLink(value: WorkspaceRoute(scope: WorkspaceScope(projectID: project.id, title: project.title))) {
                        Label("Workspace", systemImage: "square.stack.3d.up")
                    }
                    .accessibilityIdentifier("ws.open")
                    .accessibilityHint("Opens rules, instructions, files, chats and artifacts")
                    NavigationLink { BotAssignmentView(model: assignment) } label: {
                        LabeledContent {
                            Text(assignment.summary(name: { app.botName($0) }))
                                .foregroundStyle(HMDesign.text2).multilineTextAlignment(.trailing)
                        } label: {
                            Label("Assigned bots", icon: .bots)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    .accessibilityIdentifier("ws.assign")
                    .accessibilityHint("Choose which bots can work in this project")
                } header: {
                    if contents.phase == .loaded, contents.detail.contentsLine != nil { HMHeader("In this project") }
                } footer: { Group {
                    if contents.phase != .loaded || contents.detail.contentsLine == nil { Text("Rules, instructions, files, chats and artifacts.") }
                }.foregroundStyle(HMDesign.text2) }.hmRows()
            }
            if project.hermes == nil {
            ManageProjectSection(project: project)  // build5 manage hook
            Section(header: HMHeader("Catalog bots")) {
                let links = snapshot.botLinks(for: project, bots: app.bots)
                if links.isEmpty {
                    Text("No bot is listed for this project in the catalog.").foregroundStyle(HMDesign.text2)
                }
                ForEach(links) { link in
                    if let bot = link.bot {
                        NavigationLink(value: bot) { Label(link.displayName, icon: .bot) }
                    } else {
                        Label(link.displayName, systemImage: "person.crop.circle.badge.questionmark")
                            .foregroundStyle(HMDesign.text2)
                            .accessibilityHint("This bot isn't available on this device right now")
                    }
                }
            }.hmRows()
            Section(header: HMHeader("Sources")) {
                if project.sources.isEmpty { Text("No sources listed.").foregroundStyle(HMDesign.text2) }
                ForEach(Array(project.sources.enumerated()), id: \.offset) { _, s in
                    VStack(alignment: .leading, spacing: HMDesign.micro) {
                        Text(s.source)
                        Text(s.provider).font(HMDesign.data).foregroundStyle(HMDesign.text2)
                    }
                    .accessibilityElement(children: .combine)
                }
            }.hmRows()
            Section {
                if refs.shown.isEmpty { Text("No related files.").foregroundStyle(HMDesign.text2) }
                ForEach(refs.shown) { ref in
                    NavigationLink {
                        ReferenceDetailView(reference: ref, workspaceProject: hasWorkspace ? project.id : nil)
                    } label: {
                        VStack(alignment: .leading, spacing: HMDesign.micro) {
                            Text(ref.path).font(.callout.monospaced()).foregroundStyle(HMDesign.ink)
                            Text(ref.rootName + (ref.kind == .vault ? " · vault" : ref.kind == .repo ? " · repo" : ""))
                                .font(HMDesign.data).foregroundStyle(HMDesign.text2)
                        }
                    }
                    .accessibilityLabel("\(ref.path) in \(ref.rootName)")
                    .accessibilityHint("Shows what this reference is and lets you copy its path")
                }
            } header: {
                HMHeader("Related files")
            } footer: { Group {
                if refs.hidden > 0 { Text("\(refs.hidden) \(refs.hidden == 1 ? "reference is" : "references are") hidden because \(refs.hidden == 1 ? "it isn't" : "they aren't") a safe relative path in a known root.") }
            }.foregroundStyle(HMDesign.text2) }.hmRows()
            }
        }
        .hmCanvas(tabEdge: .always)
        .navigationTitle(project.title)
        .hmPageTitle()
        .navigationBarTitleDisplayMode(.inline)
        .task(id: hasWorkspace) {
            if hasWorkspace {
                async let a: Void = assignment.load()
                async let c: Void = contents.load()
                _ = await (a, c)
            }
        }
        .onAppear {
            // "Updated by Hermes" shows once: opening the project is seeing it.
            let account = API.shared.accountID
            if growth == nil, made == nil, ProjectSeen.isUnseen(project.updated, project: project.id, account: account) {
                growth = project.updated
            }
            ProjectSeen.markSeen(project.updated, project: project.id, account: account)
        }
        .alert("Couldn't update this project", isPresented: Binding(get: { autoError != nil }, set: { if !$0 { autoError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(autoError ?? "") }
    }

    private func autoAction(_ action: String) async {
        guard !autoBusy else { return }
        autoBusy = true
        defer { autoBusy = false }
        do {
            if action == "keep" { try await API.shared.keepAutoProject(id: project.id) }
            else { try await API.shared.dismissAutoProject(id: project.id) }
            NotificationCenter.default.post(name: .manageChanged, object: nil)
        } catch let f as API.AutoProjectFailure {
            autoError = f.message
        } catch {
            autoError = API.AutoProjectFailure.failed.message
        }
    }
}

/// A project Hermes just made from chats: the linked-chat count and the keep/dismiss actions.
struct SpottedProjectSection: View {
    let auto: AutoProjectInfo
    let busy: Bool
    let keep: () -> Void
    let dismiss: () -> Void
    var showChats = true

    var body: some View {
        Section {
            SpottedProjectCard(auto: auto, busy: busy, keep: keep, dismiss: dismiss, showChats: showChats)
        } footer: {
            Text("Hermes noticed this topic across your chats. Keep it as a project, or dismiss it so it isn't suggested again.").foregroundStyle(HMDesign.text2)
        }
        .hmRows()
    }
}

/// The keep/dismiss content on its own, so a screenshot can render it without a List.
struct SpottedProjectCard: View {
    let auto: AutoProjectInfo
    let busy: Bool
    let keep: () -> Void
    let dismiss: () -> Void
    var showChats = true

    var body: some View {
        VStack(alignment: .leading, spacing: HMDesign.small) {
            if showChats {
                Label(auto.chats == 1 ? "1 linked chat" : "\(auto.chats) linked chats",
                      systemImage: "bubble.left.and.bubble.right")
                    .font(HMDesign.data).foregroundStyle(HMDesign.text2)
            }
            HStack(spacing: HMDesign.small) {
                Button(action: keep) {
                    Label("Keep", systemImage: "checkmark.circle.fill")
                        .frame(maxWidth: .infinity).frame(minHeight: HMDesign.touch)
                }.hmButton(.primary, classic: .prominent).disabled(busy)
                Button(action: dismiss) {
                    Label("Dismiss", systemImage: "xmark.circle")
                        .frame(maxWidth: .infinity).frame(minHeight: HMDesign.touch)
                }.hmButton(.quiet, classic: .bordered).disabled(busy)
            }
        }
    }
}

/// One of Hermes's own Projects: its chats (the ones run inside its folders) and a new chat that starts there.
private struct HermesProjectSection: View {
    @Environment(AppModel.self) private var app
    let project: Project
    @State private var chats: [SessionSummary] = []
    @State private var canStart = true
    @State private var loaded = false
    @State private var failure: String?

    private var defaultBot: Bot? { app.bots.first { $0.id == "default" } ?? app.bots.first }

    var body: some View {
        Section {
            if canStart, let bot = defaultBot {
                NavigationLink(value: ChatRef(profile: bot.id, sessionId: nil, startIn: project.id)) {
                    Label("New chat in \(project.hermes?.folder ?? project.title)", systemImage: "square.and.pencil")
                        .font(.body.weight(.semibold))
                }
                .accessibilityHint("Starts a chat that works in this project's folder on your Mac")
            }
            if let failure {
                Text(failure).foregroundStyle(HMDesign.text2)
                Button("Try again") { Task { await load() } }
            } else if !loaded {
                HStack { Spacer(); ProgressView(); Spacer() }
            } else if chats.isEmpty {
                Text("No chats yet. Chats you run in this project's folder, here or on the desktop, show up here.")
                    .foregroundStyle(HMDesign.text2)
            }
            ForEach(chats) { s in
                NavigationLink(value: ChatRef(profile: s.profile, sessionId: s.id)) {
                    SessionRow(session: s, botName: app.botName(s.profile))
                }
            }
        } header: {
            HMHeader("Chats")
        } footer: { Group {
            if !canStart {
                Text("This project's folder isn't on your Mac anymore. Fix it in the Hermes desktop app to start chats here.")
            } else {
                Text("From Hermes's Projects on your Mac. Rename it or change its folders in the desktop app.")
            }
        }.foregroundStyle(HMDesign.text2) }
        .hmRows()
        .task(id: project.id) { await load() }
    }

    private func load() async {
        do {
            let page = try await API.shared.hermesProjectChats(project.id)
            chats = page.data
            canStart = page.canStart
            failure = nil
        } catch {
            failure = "Couldn't load this project's chats."
        }
        loaded = true
    }
}

/// One short note at the top of a project: what Hermes just did in it.
struct ProjectNewsSection: View {
    let title: String
    let symbol: String
    let line: String
    var at: Date? = nil

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: HMDesign.micro) {
                HStack(spacing: HMDesign.small) {
                    Label(title, systemImage: symbol).font(HMDesign.data.weight(.semibold)).foregroundStyle(HMDesign.accent)
                    if let at {
                        Text(at.formatted(.relative(presentation: .named))).font(HMDesign.data).foregroundStyle(HMDesign.text3)
                    }
                }
                Text(line).font(.subheadline).foregroundStyle(HMDesign.text2)
            }
            .accessibilityElement(children: .combine)
        }
        .hmRows()
    }
}

/// What a project holds, each part only when it has something: rules, instructions, files and linked chats.
/// Rules and instructions open their editors; files and chats open the workspace on that section.
struct ProjectContentsRows: View {
    @Environment(AppModel.self) private var app
    let model: WorkspaceProjectModel
    let scope: WorkspaceScope

    var body: some View {
        if model.phase == .loaded {
            let d = model.detail
            if !d.rules.isEmpty {
                NavigationLink { RulesView(model: model) } label: {
                    row("Rules", WorkspaceText.preview(d.rules), PrometheusIcon.shieldCheck.symbol)
                }
                .accessibilityIdentifier("project.rules")
            }
            if !d.instructions.isEmpty {
                NavigationLink { InstructionsView(model: model) } label: {
                    row("Instructions", WorkspaceText.preview(d.instructions), "text.alignleft")
                }
                .accessibilityIdentifier("project.instructions")
            }
            if !d.files.isEmpty || !d.artifacts.isEmpty {
                NavigationLink(value: WorkspaceRoute(scope: scope, tab: d.files.isEmpty ? "artifacts" : "context")) {
                    row(fileTitle(d), (d.files.map(\.name) + d.artifacts.map(\.name)).joined(separator: ", "), "doc.text")
                }
                .accessibilityIdentifier("project.files")
            }
            if !d.chats.isEmpty {
                NavigationLink(value: WorkspaceRoute(scope: scope, tab: "chats")) {
                    row(d.chats.count == 1 ? "1 chat" : "\(d.chats.count) chats",
                        d.chats.prefix(2).map { $0.title?.nilIfEmpty ?? "Untitled chat" }.joined(separator: "\n"),
                        "bubble.left.and.bubble.right")
                }
                .accessibilityIdentifier("project.chats")
            }
        }
    }

    private func fileTitle(_ d: WorkspaceDetail) -> String {
        let n = d.files.count + d.artifacts.count
        return n == 1 ? "1 file" : "\(n) files"
    }

    private func row(_ title: String, _ detail: String, _ symbol: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: HMDesign.micro) {
                Text(title).font(HMDesign.rowTitle).foregroundStyle(HMDesign.ink)
                Text(detail).font(.subheadline).foregroundStyle(HMDesign.text2).lineLimit(2)
            }
        } icon: { HMIcon(symbol) }
        .accessibilityElement(children: .combine)
    }
}

/// "New project from a chat": pick a recent chat; Hermes reads it (and related ones) and fills in the project.
struct NewProjectFromChatView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    /// Bots whose chats can become projects on this Mac (the workspace bots, plus the main one).
    let profiles: Set<String>
    @State private var chats: [SessionSummary]?
    @State private var failed = false
    @State private var making: SessionSummary?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let chats {
                    Section {
                        if chats.isEmpty {
                            Text("No recent chats from bots that can make projects.").foregroundStyle(HMDesign.text2)
                        }
                        ForEach(chats) { s in
                            Button { Task { await make(from: s) } } label: {
                                HStack {
                                    SessionRow(session: s, botName: app.botName(s.profile))
                                    if making?.id == s.id { ProgressView() }
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(making != nil)
                            .accessibilityHint("Hermes makes a project from this chat")
                        }
                    } footer: {
                        Text("Hermes reads the chat and related ones, then fills in the title, rules, instructions, Context.md and files, and links the chats. Nothing in the chat changes.").foregroundStyle(HMDesign.text2)
                    }
                    .hmRows()
                } else if failed {
                    VStack(alignment: .leading, spacing: HMDesign.small) {
                        Label("Couldn't load your chats.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(HMDesign.text2)
                        Button("Try again") { Task { await load() } }.hmTouchTarget()
                    }
                } else {
                    HStack { Spacer(); ProgressView("Loading chats…"); Spacer() }.listRowBackground(Color.clear)
                }
            }
            .hmCanvas()
            .navigationTitle("New project from a chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(making != nil) }
            }
            .safeAreaInset(edge: .bottom) {
                if let making {
                    Label("Hermes is reading “\(making.title?.nilIfEmpty ?? "this chat")”…", systemImage: "gearshape.2")
                        .font(.footnote).foregroundStyle(HMDesign.text2)
                        .padding(HMDesign.small)
                        .frame(maxWidth: .infinity)
                        .background(.bar)
                }
            }
            .alert("Couldn't make the project", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
        }
        .interactiveDismissDisabled(making != nil)
        .task { await load() }
    }

    private func load() async {
        failed = false
        do {
            let page = try await API.shared.sessions(cursor: nil)
            chats = Array(page.data
                .filter { profiles.contains($0.profile) && $0.archived != true }
                .sorted { ($0.lastActive ?? $0.startedAt ?? 0) > ($1.lastActive ?? $1.startedAt ?? 0) }
                .prefix(30))
        } catch {
            if Task.isCancelled { return }
            failed = chats == nil
        }
    }

    private func make(from s: SessionSummary) async {
        guard making == nil else { return }
        making = s
        defer { making = nil }
        do {
            let made = try await API.shared.makeProject(profile: s.profile, session: s.id)
            dismiss()
            NotificationCenter.default.post(name: .openAutoProject, object: AutoProjectOpen(id: made.id, made: made))
        } catch let f as API.AutoProjectFailure {
            error = f.message
        } catch {
            self.error = API.AutoProjectFailure.failed.message
        }
    }
}
