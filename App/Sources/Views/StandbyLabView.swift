import SwiftUI

/// Settings > Voice > Wake phrase > Teach it your voice (docs/voice/STANDBY.md, section 7): five good takes, one a tap, each
/// ending by itself. The microphone is on from Start to the fifth take, or until he leaves.
struct WakePhraseTeachingView: View {
    let store: WakePhraseStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    private var teacher: StandbyTeacher { store.teacher }
    private var listening: Bool { teacher.stage == .recording }

    var body: some View {
        Form {
            Section {
                VStack(spacing: HMDesign.medium) {
                    Image(systemName: listening ? "waveform" : teacher.hasAll ? "checkmark.circle" : "mic.fill")
                        .font(.largeTitle)
                        .foregroundStyle(listening || teacher.hasAll ? HMDesign.success : HMDesign.text2)
                        .symbolEffect(.variableColor.iterative, isActive: listening)
                        .frame(minHeight: HMDesign.touch)
                        .accessibilityHidden(true)
                    Text("“\(store.phrase)”").font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("teach.phrase")
                    // One button all along: VoiceOver keeps its place while a take runs.
                    Button(action: tap) {
                        HStack(spacing: HMDesign.small) {
                            if teacher.action == nil, !listening { ProgressView().accessibilityHidden(true) }
                            Text(teacher.action ?? teacher.waiting).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    // Not `disabled`: that would fade "Listening…", the one word he looks for now.
                    // With all five there, "Teach Again" must not look like the next thing to do.
                    .hmButton(teacher.hasAll ? .quiet : .primary, classic: teacher.hasAll ? .bordered : .prominent)
                    .allowsHitTesting(teacher.action != nil)
                    .accessibilityIdentifier("teach.button")
                    if let note = StandbyTeacher.note(teacher.stage, listening: store.panel.state == .listening) {
                        Text(note).font(.footnote).foregroundStyle(teacher.hasAll ? HMDesign.text2 : HMDesign.warningText).multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("teach.note")
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, HMDesign.small)
            } footer: {
                Text("Tap, then say it once. It stops by itself. Only the spelling stays, on this iPhone. The sound is not kept.").foregroundStyle(HMDesign.text2)
            }
            .hmRows()
            Section {
                ForEach(WakePhrasePanel.rows(phrase: store.phrase, takes: teacher.shown)) { row in
                    TakeRow(row: row, hint: teacher.hint, refused: refused) { teacher.forget(row.spelling) }
                }
            } header: { HMHeader("\(min(teacher.shown.count, StandbyTeacher.goal)) of \(StandbyTeacher.goal)") } footer: {
                Text(footer).foregroundStyle(HMDesign.text2)
            }
            .hmRows()
        }
        .hmCanvas(tabEdge: .always)
        .navigationTitle("Teach it your voice")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { teacher.close() }
        .onChange(of: scenePhase) { if $1 == .background { teacher.close() } }
    }

    private var refused: Bool { if case .refused = teacher.last { return true } else { return false } }

    private var footer: String {
        if teacher.isOpen, teacher.shown.count < teacher.takes.count { return "What it learned before stays until your first good take." }
        return "These are spellings of how you sound. Delete one that looks like something else."
    }

    private func tap() {
        switch teacher.stage {
        case .opening, .recording, .spelling: return
        case .ready:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            teacher.take()
        case .stopped(.microphoneOff):
            if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
            teacher.close()
        case .closed, .done, .stopped: Task { await store.teach() }
        }
    }
}

/// One of the five: what it was spelled as, the one he is at, or one to come.
private struct TakeRow: View {
    let row: WakePhrasePanel.TakeRow
    let hint: String
    let refused: Bool
    let delete: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private var isTaken: Bool { row.kind != .next && row.kind != .later }

    var body: some View {
        let large = typeSize.isAccessibilitySize
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: HMDesign.medium))
        layout {
            HStack(spacing: HMDesign.medium) {
                if !large {
                    Image(systemName: isTaken ? "checkmark.circle.fill" : "\(min(row.id, 50)).circle")
                        .foregroundStyle(isTaken ? HMDesign.success : row.kind == .next ? HMDesign.accent : HMDesign.text3)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(isTaken ? "“\(row.spelling)”" : "Take \(row.id)").foregroundStyle(row.kind == .later ? HMDesign.text3 : HMDesign.ink)
                    if !detail.isEmpty {
                        Text(detail).font(.footnote).foregroundStyle(row.kind == .next && refused ? HMDesign.warningText : HMDesign.text2)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("teach.row.\(row.id)")
            if row.kind == .learned {
                Button(role: .destructive, action: delete) {
                    Image(systemName: "trash").frame(minWidth: HMDesign.touch, minHeight: HMDesign.touch).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete “\(row.spelling)”")
                .accessibilityIdentifier("teach.delete.\(row.id)")
            }
        }
        .frame(minHeight: HMDesign.touch)
    }

    private var detail: String { row.kind == .next ? hint : row.text }
}

// MARK: the chat

/// Settings > Voice > Wake phrase > Chat: a new one, or one of his recent chats.
struct WakePhraseChatPicker: View {
    let store: WakePhraseStore
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var chats: [SessionSummary]?
    @State private var problem = false

    private var chosen: String? { store.target.session.map { "\(store.target.profile ?? "default")/\($0)" } }

    var body: some View {
        Form {
            Section { choice(WakePhraseChats.new, detail: "Say it again within 15 minutes and it goes on in the same one.", key: nil) }.hmRows()
            Section {
                if let chats {
                    ForEach(chats, id: \.key) { choice($0.displayTitle, detail: app.botName($0.profile), key: $0.key) }
                    if chats.isEmpty { Text("No recent chats.").foregroundStyle(HMDesign.text2) }
                } else if problem {
                    Text("Your Mac isn’t answering.").foregroundStyle(HMDesign.text2)
                    Button("Try Again") { Task { await load() } }
                } else {
                    ProgressView().accessibilityLabel("Loading chats")
                }
            } header: { HMHeader("Always the same chat") }
            .hmRows()
        }
        .hmCanvas(tabEdge: .always)
        .navigationTitle("Chat")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func choice(_ title: String, detail: String, key: String?) -> some View {
        Button { store.pin(key); dismiss() } label: {
            HStack {
                WakePhraseText(title, detail: detail).foregroundStyle(HMDesign.ink)
                Spacer(minLength: HMDesign.small)
                if chosen == key { Image(systemName: "checkmark").foregroundStyle(HMDesign.accent).accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen == key ? .isSelected : [])
        .accessibilityIdentifier(key == nil ? "wakeChat.new" : "wakeChat.recent")
    }

    private func load() async {
        problem = false
        let found = await WakePhraseChats.recent()
        problem = found == nil
        chats = found
    }
}

@MainActor
enum WakePhraseChats {
    static let new = "A new chat"

    /// His own chats, newest first, as the chat list shows them. Nil when the Mac does not answer.
    static func recent(_ profile: String? = nil) async -> [SessionSummary]? {
        try? await API.shared.sessions(cursor: nil, profile: profile, exclude: ["cron", "oneshot", "subagent", "tool"]).data
    }

    /// The pinned chat's name, from the app's memory when it is open and else from the Mac. Nil when nobody knows.
    static func title(of target: StandbyTarget, app: AppModel) async -> String? {
        guard let session = target.session, let profile = target.profile else { return nil }
        let open = app.openChats.map(\.1).first { $0.profile == profile && $0.sessionId == session }
        if let title = open?.title, !title.isEmpty { return title }
        return await recent(profile)?.first { $0.id == session }?.displayTitle
    }
}
