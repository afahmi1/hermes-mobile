import SwiftUI

struct IdentityChangeBar: View {
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    let store: BotIdentityStore
    let section: IdentitySection
    let failure: IdentityFailure?
    let undo: () async -> Void

    private var change: BotIdentityStore.Change? {
        store.change?.section == section ? store.change : nil
    }

    var body: some View {
        let change = change
        Group {
            if let failure = failure ?? store.loadFailure {
                Text(failure.isConflict ? "The bot changed this. The current version is shown." : failure.message)
                    .foregroundStyle(HMDesign.dangerText)
                    .modifier(IdentityNoticeStyle())
            } else if let change {
                let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                    : AnyLayout(HStackLayout(spacing: HMDesign.small))
                layout {
                    Text(change.kind.message).fontWeight(.semibold)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("identity.savedNote")
                    if change.kind != .undone, store.document?.canUndo(section) == true {
                        Button { Task { await undo() } } label: {
                            Text("Undo").foregroundStyle(HMDesign.link).hmTouchTarget()
                        }
                        .disabled(store.busy)
                        .accessibilityIdentifier("identity.undo")
                    }
                }
                .modifier(IdentityNoticeStyle())
            }
        }
        .task(id: change?.id) {
            guard let change else { return }
            if voiceOver { AccessibilityNotification.Announcement(change.kind.message).post() }
            do { try await Task.sleep(for: .seconds(voiceOver ? 15 : 8)) }
            catch { return }
            store.clearChange(change.id)
        }
        .onDisappear { if let change { store.clearChange(change.id) } }
    }
}

struct IdentityUndoMenu: View {
    let busy: Bool
    let undo: () async -> Void

    var body: some View {
        Menu {
            Button { Task { await undo() } } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                .accessibilityIdentifier("identity.history.undo")
        } label: {
            Image(systemName: "ellipsis").hmTouchTarget()
        }
        .disabled(busy)
        .accessibilityLabel("Identity actions")
        .accessibilityIdentifier("identity.history")
    }
}

private struct IdentityNoticeStyle: ViewModifier {
    func body(content: Content) -> some View {
        content.font(.footnote)
            .foregroundStyle(HMDesign.text2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, HMDesign.gutter)
            .padding(.vertical, HMDesign.small)
            .background(HMDesign.bar, ignoresSafeAreaEdges: .bottom)
            .overlay(alignment: .top) { Rectangle().fill(HMDesign.separator).frame(height: 0.5) }
    }
}