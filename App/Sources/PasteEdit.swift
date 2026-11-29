import Foundation

/// The paste sheet's write-back. The sheet edits its own copy of the text (a UIKit text view, no SwiftUI binding),
/// so typing never touches the composer's model; the edited text goes back exactly once, when the sheet closes.
@MainActor
final class PasteEdit {
    private(set) var edited = false
    private var finished = false

    /// The text in the sheet changed.
    func noteEdit() { edited = true }

    /// The sheet is closing (Done, swipe down, leaving the chat): the text to save, or nil when nothing changed,
    /// it was already saved, or the paste was removed. `current` is read only when there is something to save.
    func finish(current: () -> String) -> String? {
        guard !finished else { return nil }
        finished = true
        guard edited else { return nil }
        var text = current()
        text.makeContiguousUTF8()     // UIKit's text is a bridged NSString; the model keeps native strings
        return text
    }

    /// Remove was chosen: nothing is written back after it.
    func discard() { finished = true }
}

/// T3-style long pastes: a paste this big leaves the composer and rides as a removable chip,
/// sent with the next message instead of flooding the text field.
enum PasteSplit {
    static let threshold = 2_000
    /// At least `threshold` characters. Walks at most that far: counting a 2 MB paste would read all of it.
    static func collapse(_ pasted: String) -> Bool {
        pasted.index(pasted.startIndex, offsetBy: threshold, limitedBy: pasted.endIndex) != nil
    }
}
