import SwiftUI

extension IdentitySection {
    var title: String {
        switch self {
        case .user: "About You"
        case .memory: "Memory"
        case .personality: "Personality"
        }
    }

    var symbol: String {
        switch self {
        case .user: "person.crop.circle"
        case .memory: "bookmark"
        case .personality: "text.bubble"
        }
    }

    var emptyTitle: String {
        switch self {
        case .user, .memory: "No facts yet"
        case .personality: "No personality yet"
        }
    }

    var example: String {
        switch self {
        case .user: "Add something about you, like “I prefer metric units.”"
        case .memory: "Add something to remember, like “The field guide is on loan until Friday.”"
        case .personality: "Describe how this bot should act, like “Give the short answer first.”"
        }
    }
}

/// Scoped to a single BotDetailView. Child destinations share this store, not a cache across bots.
struct BotIdentityCards: View {
    @State private var store: BotIdentityStore

    init(bot: String) { _store = State(initialValue: BotIdentityStore(bot: bot)) }

    var body: some View {
        Section {
            if let document = store.document {
                ForEach(IdentitySection.allCases) { section in
                    NavigationLink {
                        if section == .personality { BotPersonalityView(store: store) }
                        else { BotFactsView(store: store, section: section) }
                    } label: {
                        BotIdentityCard(section: section, document: document)
                    }
                    .accessibilityIdentifier("identity.card.\(section.rawValue)")
                }
                .hmRows()
            } else if let failure = store.loadFailure {
                VStack(alignment: .leading, spacing: HMDesign.micro) {
                    Text(failure.message).foregroundStyle(HMDesign.text2)
                    if failure != .notAllowed && failure != .notFound {
                        Button("Try again") { Task { await store.load() } }.hmTouchTarget()
                    }
                }
                .hmRows()
            } else {
                HMLoadingRows(label: "Loading identity", rows: 3)
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
        } header: {
            HMHeader("Identity")
        }
        .task { if store.document == nil { await store.load() } }
    }
}

private struct BotIdentityCard: View {
    @Environment(\.dynamicTypeSize) private var size
    let section: IdentitySection
    let document: IdentityDocument

    private var preview: String {
        let text: String
        if let facts = document.entries(in: section) {
            text = facts.entries.prefix(2).map(\.text).joined(separator: " · ")
        } else {
            text = String(document.personality.text.prefix(300))
        }
        return text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private var count: String {
        if let facts = document.entries(in: section) {
            let count = facts.entries.count
            return count == 1 ? "1 fact" : "\(count) facts"
        }
        return "\(document.personality.used.formatted()) chars"
    }

    var body: some View {
        HStack(alignment: .top, spacing: HMDesign.medium) {
            if !size.isAccessibilitySize {
                Image(systemName: section.symbol)
                    .font(.body.weight(.medium))
                    .foregroundStyle(HMDesign.accent)
                    .frame(width: 32, height: 32)
                    .background(HMDesign.selectedFill, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: HMDesign.micro) {
                if size.isAccessibilitySize {
                    Text(section.title).font(HMDesign.rowTitle).foregroundStyle(HMDesign.ink)
                    countLabel
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text(section.title).font(HMDesign.rowTitle).foregroundStyle(HMDesign.ink)
                        Spacer(minLength: HMDesign.small)
                        countLabel
                    }
                }
                Text(preview.isEmpty ? section.emptyTitle : preview)
                    .font(.subheadline)
                    .foregroundStyle(HMDesign.text2)
                    .lineLimit(2)
            }
        }
        .frame(minHeight: HMDesign.touch, alignment: .leading)
        .padding(.vertical, HMDesign.micro)
        .accessibilityElement(children: .combine)
    }

    private var countLabel: some View {
        Text(count).font(HMDesign.number(.caption)).foregroundStyle(HMDesign.text3)
    }
}

struct BotFactsView: View {
    let store: BotIdentityStore
    let section: IdentitySection
    @State private var query = ""
    @State private var edit: IdentityEdit?
    @State private var failure: IdentityFailure?

    var body: some View {
        List {
            if let facts = store.document?.entries(in: section) {
                Section {
                    IdentityUsage(used: facts.used, limit: facts.limit)
                    if !facts.enabled {
                        Text("This store is off. You can still edit its facts.")
                            .font(.footnote).foregroundStyle(HMDesign.text2)
                    }
                    if facts.entries.count > 6 {
                        HMSearchField(prompt: "Search facts", query: $query)
                            .accessibilityIdentifier("identity.search")
                    }
                }
                .hmRows()
                Section {
                    if facts.entries.isEmpty {
                        IdentityEmpty(section: section)
                    } else {
                        let visible = facts.entries.filter {
                            facts.entries.count <= 6 || query.isEmpty || $0.text.localizedStandardContains(query)
                        }
                        if visible.isEmpty { Text("No matching facts.").foregroundStyle(HMDesign.text2) }
                        ForEach(visible) { entry in
                            Button { edit = IdentityEdit(section: section, fact: entry) } label: {
                                Text(entry.text)
                                    .foregroundStyle(HMDesign.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, minHeight: HMDesign.touch, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(store.busy)
                            .accessibilityIdentifier("identity.fact.\(entry.id)")
                            .swipeActions(edge: .trailing) {
                                Button {
                                    Task { await apply(.delete(section, id: entry.id)) }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                .tint(HMDesign.danger)
                                .disabled(store.busy)
                            }
                        }
                    }
                }
                .hmRows()
            }
        }
        .hmCanvas()
        .navigationTitle(section.title)
        .scrollDismissesKeyboard(.immediately)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { edit = IdentityEdit(section: section) } label: {
                    Image(systemName: "plus").hmTouchTarget()
                }
                .disabled(store.busy)
                .accessibilityLabel("Add fact")
                .accessibilityIdentifier("identity.add")
            }
        }
        .sheet(item: $edit) { BotIdentityEditor(store: store, edit: $0) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            IdentityChangeBar(store: store, section: section, failure: failure) { await apply(.undo(section)) }
        }
        .refreshable { await store.load() }
    }

    private func apply(_ action: IdentityAction) async {
        failure = nil
        do { try await store.perform(action) }
        catch let error as IdentityFailure { failure = error }
        catch { failure = .failed }
    }
}

struct BotPersonalityView: View {
    let store: BotIdentityStore
    @State private var edit: IdentityEdit?
    @State private var failure: IdentityFailure?

    var body: some View {
        ScrollView {
            if let personality = store.document?.personality {
                VStack(alignment: .leading, spacing: HMDesign.medium) {
                    IdentityUsage(used: personality.used, limit: personality.limit)
                    Button { edit = IdentityEdit(section: .personality, personality: personality) } label: {
                        Group {
                            if personality.text.isEmpty {
                                IdentityEmpty(section: .personality)
                            } else {
                                Text(personality.text)
                                    .foregroundStyle(HMDesign.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: HMDesign.touch, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.busy)
                    .accessibilityHint("Opens the personality editor")
                    .accessibilityIdentifier("identity.personality.text")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(HMDesign.gutter)
            }
        }
        .hmCanvas()
        .navigationTitle(IdentitySection.personality.title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Edit") {
                    if let personality = store.document?.personality {
                        edit = IdentityEdit(section: .personality, personality: personality)
                    }
                }
                .frame(minHeight: HMDesign.touch)
                .disabled(store.busy || store.document == nil)
                .accessibilityLabel("Edit personality")
                .accessibilityIdentifier("identity.personality.edit")
            }
        }
        .fullScreenCover(item: $edit) { BotIdentityEditor(store: store, edit: $0) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            IdentityChangeBar(store: store, section: .personality, failure: failure) { await undo() }
        }
        .refreshable { await store.load() }
    }

    private func undo() async {
        failure = nil
        do { try await store.perform(.undo(.personality)) }
        catch let error as IdentityFailure { failure = error }
        catch { failure = .failed }
    }
}

struct IdentityUsage: View {
    let used: Int
    let limit: Int
    private var level: Double { min(1, max(0, Double(used) / Double(max(1, limit)))) }
    private var nearlyFull: Bool { level >= 0.85 }

    var body: some View {
        VStack(alignment: .leading, spacing: HMDesign.small) {
            ProgressView(value: level)
                .tint(nearlyFull ? HMDesign.warning : HMDesign.accent)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack { status; Spacer(minLength: HMDesign.small); counts }
                VStack(alignment: .leading, spacing: HMDesign.micro) { status; counts }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var status: some View {
        Text(level == 1 ? "Full" : nearlyFull ? "Almost full" : "Storage")
            .font(.footnote.weight(.medium)).foregroundStyle(nearlyFull ? HMDesign.warningText : HMDesign.text2)
    }

    private var counts: some View {
        Text("\(used.formatted()) / \(limit.formatted()) characters")
            .font(HMDesign.number(.caption)).foregroundStyle(HMDesign.text3)
    }
}

struct IdentityEmpty: View {
    let section: IdentitySection

    var body: some View {
        VStack(alignment: .leading, spacing: HMDesign.micro) {
            Text(section.emptyTitle).font(HMDesign.rowTitle).foregroundStyle(HMDesign.ink)
            Text(section.example).font(.subheadline).foregroundStyle(HMDesign.text2)
        }
        .padding(.vertical, HMDesign.small)
        .accessibilityElement(children: .combine)
    }
}
