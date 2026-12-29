import SwiftUI

struct IdentityEdit: Identifiable {
    let id = UUID()
    let section: IdentitySection
    var fact: IdentityEntry? = nil
    var personality: IdentityPersonality? = nil

    var original: String { fact?.text ?? personality?.text ?? "" }
    var title: String {
        if section == .personality { return section.fileName }
        return fact == nil ? "Add Entry" : "Edit Entry"
    }
}

struct BotIdentityEditor: View {
    @Environment(\.dismiss) private var dismiss
    let store: BotIdentityStore
    let edit: IdentityEdit
    @State private var startingFactIDs: Set<String>
    @State private var draft: String
    @State private var failure: IdentityFailure?
    @State private var showDiscard = false
    @State private var showConflict = false
    @State private var conflictPending = false
    @State private var current: IdentityDocument?
    @State private var serverCorrection = 0

    init(store: BotIdentityStore, edit: IdentityEdit) {
        self.store = store
        self.edit = edit
        _startingFactIDs = State(initialValue: Set(store.document?.entries(in: edit.section)?.entries.map(\.id) ?? []))
        _draft = State(initialValue: edit.original)
    }

    private var dirty: Bool { !draft.utf8.elementsEqual(edit.original.utf8) }
    private var blank: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var canSave: Bool { dirty && !blank && room >= 0 && !store.busy }
    private var canOverride: Bool { current != nil && !blank && room >= 0 && !store.busy }
    private var estimate: (used: Int, limit: Int) {
        let document = current ?? store.document
        if let facts = document?.entries(in: edit.section) {
            let replaced = conflictPending ? nil : edit.fact
            return (facts.usedAfterSaving(draft, replacing: replaced), facts.limit)
        }
        return (IdentityDocument.characters(draft), document?.personality.limit ?? 0)
    }
    private var room: Int { estimate.limit - estimate.used - serverCorrection }

    var body: some View {
        NavigationStack {
            Group {
                if showConflict { conflictPanel } else { writingPanel }
            }
            .hmCanvas()
            .navigationTitle(edit.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: close) { Image(systemName: "xmark").hmTouchTarget() }
                        .accessibilityLabel("Cancel")
                        .disabled(store.busy)
                        .accessibilityIdentifier("identity.cancel")
                }
                if !showConflict {
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            if conflictPending { showConflict = true }
                            else { Task { await save(override: false) } }
                        } label: {
                            Image(systemName: "checkmark").fontWeight(.semibold).hmTouchTarget()
                        }
                        .accessibilityLabel("Save")
                        .disabled(!canSave)
                        .accessibilityIdentifier("identity.save")
                    }
                }
            }
        }
        .interactiveDismissDisabled(dirty || store.busy || conflictPending)
        .alert("Discard your changes?", isPresented: $showDiscard) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard", role: .destructive) { dismiss() }
        } message: {
            Text("You haven't saved this text.")
        }
        .onChange(of: draft) { _, _ in failure = nil }
    }

    private var writingPanel: some View {
        VStack(alignment: .leading, spacing: HMDesign.small) {
            if conflictPending {
                Button("Review the bot's changes") { showConflict = true }
                    .buttonStyle(.plain)
                    .foregroundStyle(HMDesign.link)
                    .frame(minHeight: HMDesign.touch)
            }
            IdentityTextInput(text: $draft, label: edit.section == .personality ? "Personality text" : "Fact text",
                              readOnly: store.busy, compact: edit.section != .personality)
                .frame(maxWidth: .infinity, maxHeight: edit.section == .personality ? .infinity : nil)
                .background {
                    if edit.section != .personality {
                        RoundedRectangle(cornerRadius: HMDesign.panelRadius)
                            .fill(HMDesign.card)
                            .overlay {
                                RoundedRectangle(cornerRadius: HMDesign.panelRadius)
                                    .strokeBorder(HMDesign.separator, lineWidth: 0.5).allowsHitTesting(false)
                            }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: edit.section == .personality ? 0 : HMDesign.panelRadius))
            roomLabel
            if let failure, room >= 0 {
                Text(failure.message).font(.footnote).foregroundStyle(HMDesign.dangerText)
                    .accessibilityIdentifier("identity.error")
            }
            if edit.section != .personality { Spacer(minLength: 0) }
        }
        .padding(.horizontal, HMDesign.gutter)
        .padding(.top, edit.section == .personality ? HMDesign.small : HMDesign.section)
        .padding(.bottom, HMDesign.small)
    }

    private var roomLabel: some View {
        Group {
            if room < 0 {
                VStack(alignment: .leading, spacing: HMDesign.micro) {
                    Text(room == -1 ? "Cut 1 character to save." : "Cut \((-room).formatted()) characters to save.")
                    if edit.section != .personality {
                        Text("Shorten this fact, or shorten or delete another fact to make room.")
                    }
                }
                .foregroundStyle(HMDesign.warningText)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("identity.overLimit")
            } else {
                Text(room == 1 ? "1 character left" : "\(room.formatted()) characters left")
                    .foregroundStyle(HMDesign.text3)
                    .accessibilityIdentifier("identity.room")
            }
        }
        .font(.footnote)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var conflictPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: HMDesign.medium) {
                Text("The bot changed this while you were editing.")
                    .font(.headline).foregroundStyle(HMDesign.ink)
                if let failure, !failure.isConflict, room >= 0 || current == nil {
                    Text(failure.message).font(.footnote).foregroundStyle(HMDesign.dangerText)
                        .accessibilityIdentifier("identity.error")
                }
                if let current {
                    if edit.section != .personality {
                        Text("Save Mine Anyway adds your text as a new fact.")
                            .font(.subheadline).foregroundStyle(HMDesign.text2)
                    }
                    VStack(alignment: .leading, spacing: HMDesign.micro) {
                        Button("Save Mine Anyway") { Task { await save(override: true) } }
                            .buttonStyle(HMButtonStyle(kind: .primary))
                            .disabled(!canOverride)
                            .accessibilityIdentifier("identity.saveMine")
                        Button("Use Theirs") { dismiss() }
                            .buttonStyle(HMButtonStyle(kind: .quiet))
                            .disabled(store.busy)
                            .accessibilityIdentifier("identity.useTheirs")
                    }
                    roomLabel
                    conflictText(current)
                    readBlock("Your draft", draft)
                } else {
                    Button("Load current text") { Task { await reloadConflict() } }
                        .buttonStyle(HMButtonStyle(kind: .quiet)).disabled(store.busy)
                }
                Button("Keep Editing") { showConflict = false }
                    .buttonStyle(HMButtonStyle(kind: .quiet)).disabled(store.busy)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(HMDesign.gutter)
        }
        .accessibilityIdentifier("identity.conflict")
    }

    @ViewBuilder private func conflictText(_ document: IdentityDocument) -> some View {
        if let facts = document.entries(in: edit.section) {
            if let entry = facts.entries.first(where: { $0.id == edit.fact?.id }) {
                readBlock("Current text", entry.text)
            } else if facts.entries.isEmpty {
                readBlock("Current facts", "No facts remain.")
            } else {
                // Entry IDs are content hashes. A changed hash can't identify which new row replaced the old one.
                let changed = facts.entries.filter { !startingFactIDs.contains($0.id) }
                VStack(alignment: .leading, spacing: HMDesign.small) {
                    if changed.isEmpty {
                        readBlock("Current text", "That fact is no longer in the list.")
                    } else {
                        readBlock("New facts", changed.map(\.text).joined(separator: "\n\n"))
                    }
                    DisclosureGroup("All current facts") {
                        VStack(alignment: .leading, spacing: HMDesign.small) {
                            ForEach(facts.entries) { entry in Text(entry.text).textSelection(.enabled) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, HMDesign.small)
                    }
                    .frame(minHeight: HMDesign.touch, alignment: .leading)
                    .padding(.horizontal, HMDesign.medium)
                    .background(HMDesign.card, in: RoundedRectangle(cornerRadius: HMDesign.panelRadius))
                }
            }
        } else {
            readBlock("Current text", document.personality.text.isEmpty ? "No personality text." : document.personality.text)
        }
    }

    private func readBlock(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: HMDesign.small) {
            HMHeader(title)
            Text(text).foregroundStyle(HMDesign.ink).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(HMDesign.medium)
        .background(HMDesign.card, in: RoundedRectangle(cornerRadius: HMDesign.panelRadius))
    }

    private func close() {
        if dirty || conflictPending { showDiscard = true } else { dismiss() }
    }

    private func reloadConflict() async {
        await store.load()
        if store.loadFailure == nil { current = store.document }
        failure = store.loadFailure
    }

    private func save(override: Bool) async {
        guard override ? canOverride : canSave else { return }
        let draftToSave = draft
        let estimated = estimate.used
        let action: IdentityAction
        if edit.section == .personality {
            guard let revision = override ? current?.personality.revision : edit.personality?.revision else { return }
            action = .personality(text: draftToSave, revision: revision)
        } else if let entry = edit.fact, !override {
            action = .replace(edit.section, id: entry.id, text: draftToSave)
        } else {
            action = .add(edit.section, text: draftToSave)
        }
        do {
            try await store.perform(action)
            dismiss()
        } catch let error as IdentityFailure {
            failure = error
            if error.isConflict {
                serverCorrection = 0
                conflictPending = true
                showConflict = true
                current = error.current
            } else if case let .overLimit(used, limit, over) = error {
                serverCorrection = over.map { $0 + estimate.limit - estimated }
                    ?? ((used ?? estimated) - estimated + estimate.limit - (limit ?? estimate.limit))
            }
        } catch {
            failure = .failed
        }
    }
}
