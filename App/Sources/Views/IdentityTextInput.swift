import SwiftUI
import UIKit

/// Keep one native text buffer. Heading styles are attributes only, never a replacement of the typed text.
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
        input.alwaysBounceVertical = !compact
        input.accessibilityIdentifier = "identity.input"
        if !compact {
            input.textStorage.delegate = context.coordinator
            input.autocorrectionType = .no
            input.smartDashesType = .no
            input.smartQuotesType = .no
            input.smartInsertDeleteType = .no
            #if DEBUG && targetEnvironment(simulator)
            if DemoMode.isOn,
               let encoded = ProcessInfo.processInfo.environment["HM_TEST_IDENTITY_PASTE_BASE64"],
               let data = Data(base64Encoded: encoded), let fixture = String(data: data, encoding: .utf8) {
                input.installDemoPaste(fixture)
            }
            #endif
        }
        return input
    }

    func updateUIView(_ input: Input, context: Context) {
        let coordinator = context.coordinator
        coordinator.owner = self
        input.accessibilityLabel = label
        input.tintColor = UIColor(HMDesign.accent)
        if input.isEditable == readOnly { input.isEditable = !readOnly }
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        let appearance = Appearance(traits: traits, ink: UIColor(HMDesign.ink), dim: UIColor(HMDesign.text3))
        let changedAppearance = coordinator.appearance != appearance
        coordinator.appearance = appearance
        if compact, changedAppearance {
            input.font = appearance.body
            input.textColor = appearance.ink
        }
        let replaced = !coordinator.displayed.utf8.elementsEqual(text.utf8)
        if replaced {
            coordinator.displayed = text
            input.text = text
        }
        if !compact, replaced || changedAppearance {
            coordinator.invalidateAll(in: input)
        }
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

    struct Appearance: Equatable {
        let traits: UITraitCollection
        let ink: UIColor
        let dim: UIColor
        var body: UIFont { .preferredFont(forTextStyle: .body, compatibleWith: traits) }

        func heading(_ level: Int) -> UIFont {
            let style: UIFont.TextStyle = level == 1 ? .title2 : level == 2 ? .title3 : .headline
            let font = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
            guard let descriptor = font.fontDescriptor.withSymbolicTraits(.traitBold) else { return font }
            return UIFont(descriptor: descriptor, size: font.pointSize)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate, NSTextStorageDelegate {
        var owner: IdentityTextInput
        var displayed = ""
        var appearance: Appearance?
        private var pending: NSRange?
        private var restyleAll = false
        private var scheduled = false

        init(owner: IdentityTextInput) { self.owner = owner }

        func textViewDidChange(_ textView: UITextView) {
            displayed = textView.text ?? ""
            owner.text = displayed
            if !owner.compact { schedule(textView) }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            if restyleAll || pending != nil { schedule(textView) }
        }

        func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorage.EditActions,
                         range editedRange: NSRange, changeInLength delta: Int) {
            guard editedMask.contains(.editedCharacters) else { return }
            // Two mutations in the same turn can shift the first range. Revisit the buffer in that rare case.
            if pending != nil { restyleAll = true }
            pending = editedRange
        }

        func invalidateAll(in view: UITextView) {
            restyleAll = true
            schedule(view)
        }

        private func schedule(_ view: UITextView) {
            guard !scheduled else { return }
            scheduled = true
            // UIKit handles characters, selection and undo first. Apply attributes in a separate edit so
            // TextKit doesn't relocate the caret while processing the character change.
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self else { return }
                self.scheduled = false
                guard let view, view.markedTextRange == nil, let appearance = self.appearance else { return }
                let storage = view.textStorage
                let text = storage.mutableString
                let changed: NSRange
                if self.restyleAll {
                    changed = NSRange(location: 0, length: storage.length)
                } else if let pending = self.pending {
                    let lower = min(pending.location, storage.length)
                    let upper = min(NSMaxRange(pending) + 1, storage.length)
                    changed = text.lineRange(for: NSRange(location: lower, length: upper - lower))
                } else { return }
                self.restyleAll = false
                self.pending = nil

                let body: [NSAttributedString.Key: Any] = [.font: appearance.body, .foregroundColor: appearance.ink]
                if storage.length == 0 { view.typingAttributes = body }
                storage.beginEditing()
                var start = changed.location
                while start < NSMaxRange(changed) {
                    var end = 0, contentEnd = 0
                    text.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: start, length: 0))
                    storage.setAttributes(body, range: NSRange(location: start, length: end - start))
                    if let marks = Self.headingMarks(in: text, start: start, end: contentEnd) {
                        storage.addAttribute(.font, value: appearance.heading(marks.length),
                                             range: NSRange(location: start, length: contentEnd - start))
                        storage.addAttribute(.foregroundColor, value: appearance.dim, range: marks)
                    }
                    start = end
                }
                storage.endEditing()
            }
        }

        private static func headingMarks(in text: NSString, start: Int, end: Int) -> NSRange? {
            var mark = start
            while mark < end, mark - start < 3, text.character(at: mark) == 32 { mark += 1 }
            var tail = mark
            while tail < end, text.character(at: tail) == 35 { tail += 1 }
            guard (1...6).contains(tail - mark), tail == end || [9, 32].contains(text.character(at: tail)) else { return nil }
            return NSRange(location: mark, length: tail - mark)
        }
    }

    final class Input: UITextView {
        private var placedCaret = false
        #if DEBUG && targetEnvironment(simulator)
        private var demoPasteFixture = ""

        func installDemoPaste(_ fixture: String) {
            demoPasteFixture = fixture
            let bar = UIToolbar()
            bar.items = [
                UIBarButtonItem(title: "Paste fixture", style: .plain, target: self, action: #selector(pasteFixture)),
                UIBarButtonItem(title: "Undo typing", style: .plain, target: self, action: #selector(undoTyping)),
            ]
            bar.sizeToFit()
            inputAccessoryView = bar
        }

        // Drive the native paste and undo paths without the simulator's shared clipboard.
        @objc private func pasteFixture() { paste(itemProviders: [NSItemProvider(object: demoPasteFixture as NSString)]) }
        @objc private func undoTyping() { undoManager?.undo() }
        #endif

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