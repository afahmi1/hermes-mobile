import SwiftUI
import UIKit

/// A native text view keeps long files in one scrollable layout and exposes the insertion point.
struct IdentityTextInput: UIViewRepresentable {
    @Binding var text: String
    let label: String
    let readOnly: Bool
    let compact: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    func makeUIView(context: Context) -> Input {
        let input = Input()
        input.delegate = context.coordinator
        input.backgroundColor = .clear
        input.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        input.keyboardDismissMode = .interactive
        input.alwaysBounceVertical = true
        input.adjustsFontForContentSizeCategory = true
        input.accessibilityIdentifier = "identity.input"
        return input
    }

    func updateUIView(_ input: Input, context: Context) {
        context.coordinator.owner = self
        input.accessibilityLabel = label
        input.textColor = UIColor(HMDesign.ink)
        input.tintColor = UIColor(HMDesign.accent)
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
        if input.font != font { input.font = font }
        if input.isEditable == readOnly { input.isEditable = !readOnly }
        if !(input.text ?? "").utf8.elementsEqual(text.utf8) { input.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Input, context: Context) -> CGSize? {
        guard compact, let width = proposal.width, width.isFinite else { return nil }
        let line = uiView.font?.lineHeight ?? 22
        let insets = uiView.textContainerInset.top + uiView.textContainerInset.bottom
        let preferred = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let height = min(max(preferred, line * 2 + insets), line * 5 + insets)
        return CGSize(width: width, height: min(height, proposal.height ?? height))
    }

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var owner: IdentityTextInput
        init(owner: IdentityTextInput) { self.owner = owner }
        func textViewDidChange(_ textView: UITextView) { owner.text = textView.text ?? "" }
    }

    final class Input: UITextView {
        private var placedCaret = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, !placedCaret else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, !self.placedCaret else { return }
                self.placedCaret = true
                self.becomeFirstResponder()
                self.selectedTextRange = self.textRange(from: self.endOfDocument, to: self.endOfDocument)
                self.scrollRangeToVisible(self.selectedRange)
            }
        }
    }
}
