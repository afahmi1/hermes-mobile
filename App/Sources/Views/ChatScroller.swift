import SwiftUI
import UIKit

/// The UIKit scroll view behind the chat's SwiftUI `ScrollView`, so landing on the newest message can set the offset
/// from the size the list has actually measured.
///
/// Why not SwiftUI's own commands: `proxy.scrollTo("bottom")` aims at the 1 pt bottom marker's ESTIMATED place in the
/// lazy stack. The rows near it then measure themselves, the content comes out hundreds or thousands of points shorter
/// (logged -3681 pt on a real chat), and the offset stays where it was: below the last message, a blank screen. iOS 26
/// pulled it back with the follow-up `ScrollPosition` snap within milliseconds; on iOS 27 those commands keep the
/// visible rows in place instead of scrolling to a target that isn't realized, so the chat stayed blank until a
/// swipe-back changed the layout. Setting `contentOffset` from `contentSize` works on every version.
@MainActor
final class ChatScroller {
    weak var scrollView: UIScrollView? {
        didSet {
            guard scrollView !== oldValue, scrollView != nil, let pending else { return }
            self.pending = nil
            settle(keepGoing: pending)
        }
    }
    /// A landing asked for before the scroll view was found (the chat's first appearance).
    private var pending: (@MainActor () -> Bool)?
    private var settling: Task<Void, Never>?

    /// A finger on the list, or a flick still moving it. Never fight either.
    var touching: Bool {
        guard let s = scrollView else { return false }
        return s.isTracking || s.isDragging || s.isDecelerating
    }

    private func end(_ s: UIScrollView) -> CGFloat {
        ChatLanding.endOffset(content: s.contentSize.height, bounds: s.bounds.height,
                              insetTop: s.adjustedContentInset.top, insetBottom: s.adjustedContentInset.bottom)
    }

    private func move(_ s: UIScrollView, to y: CGFloat) {
        guard abs(s.contentOffset.y - y) > ChatLanding.Settler.tolerance else { return }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "HMLogGeo") {
            NSLog("HMGEO settle %.0f -> %.0f (content %.0f)", s.contentOffset.y, y, s.contentSize.height)
        }
        #endif
        s.setContentOffset(CGPoint(x: s.contentOffset.x, y: y), animated: false)
    }

    /// Makes the lazy stack draw the rows in view. When the offset was set in the same pass that swapped the rows (the
    /// saved copy for the fresh page, the first page landing at the end), the stack can sit exactly on its end with
    /// nothing realized: ScrollGeometry reads gap 0 while the screen is blank, until the next scroll event (a
    /// swipe-back starting was enough). A half-point scroll there and back is that event.
    private func realize(_ s: UIScrollView) {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "HMLogGeo") { NSLog("HMGEO realize at %.0f", s.contentOffset.y) }
        #endif
        let y = s.contentOffset.y
        s.setContentOffset(CGPoint(x: s.contentOffset.x, y: y - 0.5), animated: false)
        s.layoutIfNeeded()
        s.setContentOffset(CGPoint(x: s.contentOffset.x, y: y), animated: false)
    }

    /// One move to the measured end, for a streaming reply. False when there is no scroll view yet or a finger is down.
    @discardableResult func snapNow() -> Bool {
        guard let s = scrollView, !touching else { return false }
        move(s, to: end(s))
        return true
    }

    /// Lands on the end and keeps re-landing while the rows measure themselves, until two readings in a row agree
    /// the list rests on its end (about 2 s at most). Stops for a finger or once `keepGoing` turns false (the
    /// reader scrolled up). One settle at a time: a new one replaces the old. Returns false only when the scroll
    /// view isn't known yet; the landing then runs as soon as it is.
    @discardableResult func settle(keepGoing: @escaping @MainActor () -> Bool) -> Bool {
        settling?.cancel()
        guard scrollView != nil else {
            pending = keepGoing
            return false
        }
        settling = Task { @MainActor [weak self] in
            var settler = ChatLanding.Settler()
            while !Task.isCancelled, let self, let s = self.scrollView {
                if self.touching || !keepGoing() { return }
                let action = settler.observe(content: s.contentSize.height, offset: s.contentOffset.y, end: self.end(s))
                if case .move(let y) = action { self.move(s, to: y) }
                if action == .done || settler.finished {
                    self.realize(s)
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        return true
    }

    /// The Latest button: an animated move to the measured end (it also stops a flick mid-flight), then a settle once
    /// the animation is over, since rows measured on the way down change the end.
    @discardableResult func jump(keepGoing: @escaping @MainActor () -> Bool) -> Bool {
        guard let s = scrollView else { return false }
        settling?.cancel()
        s.setContentOffset(CGPoint(x: s.contentOffset.x, y: end(s)), animated: true)
        settling = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, let self else { return }
            self.settle(keepGoing: keepGoing)
        }
        return true
    }

    /// Moves near a row the lazy stack hasn't drawn yet, by its place in the list, so the row exists before a
    /// scrollTo(id). iOS 27 ignores scrollTo to a row that isn't realized and leaves the list where it was, which is
    /// how a pinned-message jump or Find could land on nothing. False when the scroll view isn't known yet.
    @discardableResult func approach(fraction: Double) -> Bool {
        guard let s = scrollView else { return false }
        settling?.cancel()
        let top = -s.adjustedContentInset.top
        let y = top + CGFloat(min(max(fraction, 0), 1)) * max(0, end(s) - top)
        s.setContentOffset(CGPoint(x: s.contentOffset.x, y: y), animated: false)
        s.layoutIfNeeded()
        return true
    }

    func cancel() {
        settling?.cancel()
        pending = nil
    }
}

/// Finds the scroll view a view sits in and hands it to `ChatScroller`. Put it behind the scroll view's content.
struct ScrollViewFinder: UIViewRepresentable {
    let scroller: ChatScroller

    func makeUIView(context: Context) -> FinderView {
        let view = FinderView()
        view.isUserInteractionEnabled = false
        view.scroller = scroller
        return view
    }

    func updateUIView(_ view: FinderView, context: Context) {
        view.scroller = scroller
        view.find()
    }

    final class FinderView: UIView {
        weak var scroller: ChatScroller?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            find()
        }

        func find() {
            guard window != nil, let scroller else { return }
            var view = superview
            while let v = view {
                if let s = v as? UIScrollView {
                    if scroller.scrollView !== s { scroller.scrollView = s }
                    return
                }
                view = v.superview
            }
        }
    }
}
