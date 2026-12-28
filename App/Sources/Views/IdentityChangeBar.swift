import SwiftUI

struct IdentityChangeBar: View {
    @Environment(\.dynamicTypeSize) private var size
    let store: BotIdentityStore
    let section: IdentitySection
    let failure: IdentityFailure?
    let undo: () async -> Void

    private var change: BotIdentityStore.ChangeKind? {
        store.lastChangedSection == section ? store.lastChangeKind : nil
    }
    private var canUndo: Bool { store.document?.canUndo(section) == true }

    var body: some View {
        if change != nil || canUndo || failure != nil || store.loadFailure != nil {
            let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: HMDesign.micro))
                : AnyLayout(HStackLayout(spacing: HMDesign.small))
            layout {
                VStack(alignment: .leading, spacing: HMDesign.micro) {
                    if let failure = failure ?? store.loadFailure {
                        Text(failure.isConflict ? "The bot changed this. The current version is shown." : failure.message)
                            .foregroundStyle(HMDesign.dangerText)
                    } else if let change {
                        if change == .deleted { Text("Fact deleted").fontWeight(.semibold) }
                        if change == .undone { Text("Change undone").fontWeight(.semibold) }
                        Text("New chats use this. Chats already open keep the old version.")
                            .accessibilityIdentifier("identity.savedNote")
                    } else {
                        Text("Undo the last change from this phone.")
                    }
                }
                .font(.footnote)
                .foregroundStyle(HMDesign.text2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                if canUndo {
                    Button { Task { await undo() } } label: {
                        Text("Undo")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(HMDesign.link)
                            .hmTouchTarget()
                    }
                    .disabled(store.busy)
                    .accessibilityIdentifier("identity.undo")
                }
            }
            .padding(.horizontal, HMDesign.gutter)
            .padding(.vertical, HMDesign.small)
            .background(HMDesign.bar, ignoresSafeAreaEdges: .bottom)
            .overlay(alignment: .top) { Rectangle().fill(HMDesign.separator).frame(height: 0.5) }
        }
    }
}
