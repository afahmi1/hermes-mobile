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
    private(set) var navigationGeneration = 0
    /// The reader's place while parked in history (see `ReadingAnchor`). Nil while following, and after a jump
    /// until the next row reports in.
    private var anchor: ReadingAnchor?
    var readingRow: String? { anchor?.row }
    private var heldRowIsPositioned = false

    func rowDisappeared(_ id: String) {
        if readingRow == id { heldRowIsPositioned = false }
    }

    /// The anchored row no longer exists (a live reply was replaced by its stored copy under a new id): let go of
    /// it, so the row at the top now is adopted instead of a dead id being scrolled to forever.
    func forgetReadingRow() {
        anchor = nil
        heldRowIsPositioned = false
        recoverRow?.cancel()
        recoverRow = nil
    }

    var viewportTop: CGFloat {
        guard let s = scrollView else { return 0 }
        return s.convert(CGPoint(x: s.bounds.minX, y: s.bounds.minY + s.adjustedContentInset.top), to: nil).y
    }
    var firstRowTop: CGFloat?
    var revealReadingRow: ((String) -> Void)?
    private var recoverRow: Task<Void, Never>?

    func recoverReadingRowIfNeeded() {
        guard recoverRow == nil, let id = readingRow else { return }
        recoverRow = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled, let self else { return }
            recoverRow = nil
            if readingRow == id, !heldRowIsPositioned, !touching { revealReadingRow?(id) }
        }
    }

    func holdFirstRow(_ id: String) {
        release?.cancel()
        navigationActive = false
        navigationStart = nil
        anchor = ReadingAnchor(row: id, edge: .top, position: firstRowTop ?? 0)
        heldRowIsPositioned = false
    }
    var navigationChanged: ((TimelineFollow.Event) -> Void)?
    private var release: Task<Void, Never>?
    private var fingerDown = false
    private var navigationActive = false
    private var touchObserver: TouchObserver?
    private(set) var animatingJump = false
    private(set) var movingToRow = false
    var movingProgrammatically: Bool { animatingJump || movingToRow }

    /// Observe the original touch without recognizing a gesture or delaying row controls.
    private final class TouchObserver: UIGestureRecognizer {
        weak var owner: ChatScroller?
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            owner?.fingerDown = true
            owner?.beginNavigation()
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            state = .failed
            owner?.fingerDown = false
            owner?.finishNavigation()
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            state = .failed
            owner?.fingerDown = false
            owner?.finishNavigation()
        }
        /// UIKit can reset a recognizer without ending its touch (the view left the window, a system gesture took
        /// over): a finger that is never reported up would stop every landing and restore until the next touch.
        override func reset() {
            super.reset()
            guard let owner, owner.fingerDown else { return }
            owner.fingerDown = false
            owner.finishNavigation()
        }
        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    }

    /// Where the list was when the finger came down, to tell a scroll from a tap.
    private var navigationStart: CGFloat?

    func beginNavigation() {
        if !navigationActive {
            navigationStart = scrollView?.contentOffset.y
            forgetReadingRow()
        }
        navigationActive = true
        let interruptAnimation = movingProgrammatically
        cancel(resolvingNavigation: false)
        if interruptAnimation, #available(iOS 17.4, *) { scrollView?.stopScrollingAndZooming() }
        navigationChanged?(.navigate)
    }

    func finishNavigation() {
        guard navigationActive else { return }
        release?.cancel()
        release = Task { @MainActor [weak self] in
            var previousOffset: CGPoint?
            repeat {
                try? await Task.sleep(for: .milliseconds(32))
                guard !Task.isCancelled, let self else { return }
                if !touching, let s = scrollView {
                    guard previousOffset == s.contentOffset else {
                        previousOffset = s.contentOffset
                        continue
                    }
                    resolveNavigation(s)
                    return
                }
            } while self?.scrollView != nil
        }
    }

    /// The gesture is over and the list has stopped: say where it ended up.
    private func resolveNavigation(_ s: UIScrollView) {
        navigationActive = false
        if let start = navigationStart, abs(s.contentOffset.y - start) > 8 { ScrollDiagnostics.shared.gesture() }
        navigationStart = nil
        let gap = end(s) - s.contentOffset.y
        navigationChanged?(.finishNavigation(atEnd: gap >= ChatLanding.snapPastEnd && gap < ChatLanding.followZone))
    }

    /// A row at the top of the visible band reported where it is. `top` and `bottom` are its edges below the top
    /// of the band. While the reader is parked (`holding`) the anchored edge is put back where it was; otherwise
    /// the row becomes the anchor.
    func observeRow(_ id: String, top: CGFloat?, bottom: CGFloat?, holding: Bool) {
        guard let top, let bottom, let scrollView else { return }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "HMLogGeo") {
            NSLog("HMGEO row %@ top=%.2f bottom=%.2f holding=%d touching=%d", id, top, bottom, holding, touching)
        }
        #endif
        // Our own jump to a row is in flight: where it passes through is not the reader's place, and what was
        // their place is about to be replaced (`finishRowMove`).
        if movingToRow { return }
        // Load Earlier explicitly chose this anchor while the scroll view may still report the button tap.
        if holding, !navigationActive, touching, anchor != nil { return }
        guard holding, !navigationActive, !touching, let anchor else {
            let viewport = scrollView.bounds.height - scrollView.adjustedContentInset.top - scrollView.adjustedContentInset.bottom
            self.anchor = ReadingAnchor.capture(row: id, top: top, bottom: bottom, viewport: viewport)
            heldRowIsPositioned = true
            return
        }
        guard anchor.row == id else {
            recoverReadingRowIfNeeded()
            return
        }
        recoverRow?.cancel()
        recoverRow = nil
        let measured = anchor.measured(top: top, bottom: bottom)
        heldRowIsPositioned = abs(measured - anchor.position) <= 2
        let offset = ChatLanding.restoredOffset(current: scrollView.contentOffset.y,
                                                measuredTop: measured, savedTop: anchor.position,
                                                minimum: -scrollView.adjustedContentInset.top,
                                                maximum: end(scrollView))
        // Under half a point, not the landing tolerance: content shrinking a point a frame above the reader (a row
        // collapsing, a reply re-measuring) otherwise walked the row 2 pt and snapped it back, a visible twitch.
        if move(scrollView, to: offset, as: .restore, tolerance: 0.4) {
            ScrollDiagnostics.shared.restored(drift: Double(measured - anchor.position))
        }
    }

    weak var scrollView: UIScrollView? {
        didSet {
            guard scrollView !== oldValue else { return }
            if let touchObserver { oldValue?.removeGestureRecognizer(touchObserver); fingerDown = false }
            if let scrollView {
                let observer = TouchObserver()
                observer.owner = self
                observer.cancelsTouchesInView = false
                observer.delaysTouchesEnded = false
                scrollView.addGestureRecognizer(observer)
                touchObserver = observer
            }
            #if DEBUG
            if scrollView !== oldValue, let s = scrollView, UserDefaults.standard.bool(forKey: "HMLogGeo") { DebugShot.later(s) }
            if ScrollProbe.on, let s = scrollView {
                ScrollProbe.shared.finger = { [weak self] in self?.fingerDown ?? false }
                ScrollProbe.shared.attach(s)
            }
            #endif
            guard scrollView !== oldValue, scrollView != nil, let pending else { return }
            self.pending = nil
            settle(keepGoing: pending)
        }
    }
    /// A landing asked for before the scroll view was found (the chat's first appearance).
    private var pending: (@MainActor () -> Bool)?
    /// Scrolls to the end through SwiftUI's own `ScrollPosition` (set by the chat's list). SwiftUI only draws the rows
    /// for an offset it moved to itself: a `contentOffset` set behind its back left it drawing the top of the chat while
    /// the view sat at the end (blank, seen on an iOS 27 phone). `contentOffset` stays only as a fallback.
    var swiftEnd: (() -> Void)?
    /// Called once a landing has proven the list rests on its end with rows drawn, so the chat can be shown.
    var onLanded: (() -> Void)?
    private var settling: Task<Void, Never>?
    /// Re-scrolls already spent on the current content size (see `ChatLanding.rescrollBudget`). Kept across
    /// landings on purpose.
    private var rescrollsSpent = 0
    private var rescrollContent: CGFloat = -1

    /// A finger on the list, or a flick still moving it. Never fight either.
    var touching: Bool {
        guard let s = scrollView else { return false }
        return fingerDown || s.isTracking || s.isDragging || s.isDecelerating
    }

    private func end(_ s: UIScrollView) -> CGFloat {
        ChatLanding.endOffset(content: s.contentSize.height, bounds: s.bounds.height,
                              insetTop: s.adjustedContentInset.top, insetBottom: s.adjustedContentInset.bottom)
    }

    /// The app scrolled the list (SwiftUI `scrollTo` calls made elsewhere): counted for `ScrollDiagnostics`.
    func note(_ reason: ScrollDiagnostics.Move) {
        // Latest and a jump to a pin or a Find hit are the person's own request, even mid-flick: not a fight.
        ScrollDiagnostics.shared.moved(reason, touching: touching && reason != .jump && reason != .reveal)
    }

    @discardableResult
    private func move(_ s: UIScrollView, to y: CGFloat, as reason: ScrollDiagnostics.Move,
                      tolerance: CGFloat = ChatLanding.Settler.tolerance) -> Bool {
        guard abs(s.contentOffset.y - y) > tolerance else { return false }
        note(reason)
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "HMLogGeo") {
            NSLog("HMGEO settle %.0f -> %.0f (content %.0f)", s.contentOffset.y, y, s.contentSize.height)
        }
        #endif
        s.setContentOffset(CGPoint(x: s.contentOffset.x, y: y), animated: false)
        return true
    }

    /// Rows the lazy stack has actually drawn inside the visible band. A blank landing reads 0 to 2 (the background and
    /// the finder view); a real screenful reads 10 or more.
    private func drawnRows(_ s: UIScrollView) -> Int {
        let band = CGRect(x: 0, y: s.contentOffset.y + s.adjustedContentInset.top, width: s.bounds.width,
                          height: max(1, s.bounds.height - s.adjustedContentInset.top - s.adjustedContentInset.bottom))
        var count = 0
        func walk(_ v: UIView, depth: Int) {
            guard depth < 40, count < 12 else { return }
            for c in v.subviews where !c.isHidden && c.alpha > 0.01 && !(c is ScrollViewFinder.FinderView) {
                let r = c.convert(c.bounds, to: s)
                guard r.intersects(band) else { continue }
                if c.subviews.isEmpty { count += 1 } else { walk(c, depth: depth + 1) }
            }
        }
        walk(s, depth: 0)
        return count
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
        if animatingJump { return true }
        guard let s = scrollView, !touching else { return false }
        move(s, to: end(s), as: .snap)
        return true
    }

    /// Lands on the end and keeps re-landing while the rows measure themselves, until two readings in a row agree
    /// the list rests on its end (about 2 s at most). Stops for a finger or once `keepGoing` turns false (the
    /// reader scrolled up). One settle at a time: a new one replaces the old. Returns false only when the scroll
    /// view isn't known yet; the landing then runs as soon as it is.
    @discardableResult func settle(keepGoing: @escaping @MainActor () -> Bool) -> Bool {
        if animatingJump { return true }
        settling?.cancel()
        guard scrollView != nil else {
            pending = keepGoing
            return false
        }
        settling = Task { @MainActor [weak self] in
            var settler = ChatLanding.Settler()
            var ticks = 0
            var unmoved = 0
            while !Task.isCancelled, let self, let s = self.scrollView {
                ticks += 1
                if self.touching || !keepGoing() { self.landed(); return }
                let end = self.end(s)
                let action = settler.observe(content: s.contentSize.height, offset: s.contentOffset.y, end: end)
                if case .move(let y) = action {
                    if let swiftEnd = self.swiftEnd, unmoved < 3 {
                        // SwiftUI's own end: it moves and draws together.
                        let before = s.contentOffset.y
                        self.note(.settle)
                        swiftEnd()
                        unmoved = abs(s.contentOffset.y - before) < 1 ? unmoved + 1 : 0
                    } else {
                        self.move(s, to: y, as: .settle)
                    }
                }
                if action == .done || settler.finished {
                    let content = s.contentSize.height - s.bounds.height + s.adjustedContentInset.top + s.adjustedContentInset.bottom
                    // Resting on the end is not enough: the rows must be drawn there. If they aren't, ask SwiftUI
                    // to scroll there itself, which makes it lay out that band.
                    let band = s.bounds.height - s.adjustedContentInset.top - s.adjustedContentInset.bottom
                    if abs(s.contentSize.height - self.rescrollContent) > 1 {
                        self.rescrollContent = s.contentSize.height
                        self.rescrollsSpent = 0
                    }
                    if ticks < 60, ChatLanding.shouldRescroll(drawn: self.drawnRows(s), band: band, scrollable: content,
                                                              spent: self.rescrollsSpent) {
                        self.rescrollsSpent += 1
                        #if DEBUG
                        if UserDefaults.standard.bool(forKey: "HMLogGeo") { NSLog("HMGEO undrawn at %.0f, rescroll", s.contentOffset.y) }
                        #endif
                        self.note(.settle)
                        self.swiftEnd?()
                        settler = ChatLanding.Settler()
                        try? await Task.sleep(for: .milliseconds(50))
                        continue
                    }
                    self.realize(s)
                    self.landed()
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        return true
    }

    private func landed() {
        // Text views in the rows now on screen may not have drawn after the jump (iOS 27): tell them to.
        if let s = scrollView {
            let band = s.bounds
            func visit(_ v: UIView) {
                if let t = v as? ProseTextView {
                    if t.convert(t.bounds, to: s).intersects(band) { t.redraw() }
                    return
                }
                v.subviews.forEach(visit)
            }
            visit(s)
        }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "HMLogGeo"), let s = scrollView {
            NSLog("HMGEO landed offset=%.0f content=%.0f drawn=%d", s.contentOffset.y, s.contentSize.height, drawnRows(s))
        }
        ScrollProbe.shared.note("landed")
        #endif
        onLanded?()
    }

    /// The Latest button: an animated move to the measured end (it also stops a flick mid-flight), then a settle once
    /// the animation is over, since rows measured on the way down change the end.
    @discardableResult func jump(keepGoing: @escaping @MainActor () -> Bool) -> Bool {
        guard let s = scrollView else { return false }
        release?.cancel()
        navigationActive = false
        navigationStart = nil
        settling?.cancel()
        note(.jump)
        animatingJump = true
        s.setContentOffset(CGPoint(x: s.contentOffset.x, y: end(s)), animated: !UIAccessibility.isReduceMotionEnabled)
        settling = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, let self else { return }
            self.animatingJump = false
            self.settle(keepGoing: keepGoing)
        }
        return true
    }

    /// Moves near a row the lazy stack hasn't drawn yet, by its place in the list, so the row exists before a
    /// scrollTo(id). iOS 27 ignores scrollTo to a row that isn't realized and leaves the list where it was, which is
    /// how a pinned-message jump or Find could land on nothing. False when the scroll view isn't known yet.
    @discardableResult func approach(fraction: Double) -> Bool {
        guard let s = scrollView else { return false }
        cancel()
        note(.reveal)
        movingToRow = true
        let top = -s.adjustedContentInset.top
        let y = top + CGFloat(min(max(fraction, 0), 1)) * max(0, end(s) - top)
        s.setContentOffset(CGPoint(x: s.contentOffset.x, y: y), animated: false)
        s.layoutIfNeeded()
        return true
    }

    /// The jump to a row landed: the reader's place is wherever that is, taken from the next row to report in.
    func finishRowMove() {
        movingToRow = false
        anchor = nil
    }

    /// Stops every pending landing, settle, restore and jump. A gesture whose end was still being waited for
    /// (a flick decelerating) is resolved now, unless a finger is still down: left open, the list stayed
    /// "navigating" after a pin jump mid-flick or a tab switch, and neither followed replies nor held its place.
    func cancel(resolvingNavigation: Bool = true) {
        navigationGeneration &+= 1
        release?.cancel()
        if resolvingNavigation, navigationActive, !fingerDown, let s = scrollView { resolveNavigation(s) }
        movingToRow = false
        recoverRow?.cancel()
        recoverRow = nil
        animatingJump = false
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

#if DEBUG
/// `-HMLogGeo YES`: 0.3 s and 1.5 s after each landing, saves what the window shows to Documents/landing-N-*.png and
/// logs how many subviews of the scroll view intersect the visible band, so a device run proves whether rows drew.
@MainActor
enum DebugShot {
    static var n = 0
    static func later(_ s: UIScrollView) {
        if n == 0 {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasPrefix("landing-") {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
            }
        }
        n += 1
        let k = n
        for (delay, tag) in [(1.0, "a"), (2.5, "b"), (5.0, "c")] {
            Task { @MainActor [weak s] in
                try? await Task.sleep(for: .seconds(delay))
                guard let s, let window = s.window else { return }
                let band = CGRect(x: 0, y: s.contentOffset.y + s.adjustedContentInset.top, width: s.bounds.width,
                                  height: s.bounds.height - s.adjustedContentInset.top - s.adjustedContentInset.bottom)
                let drawn = s.subviews.filter { !$0.isHidden && $0.alpha > 0.01 && $0.frame.intersects(band) }.count
                let all = s.subviews.count
                let deep = Self.leafCount(s, band: band)
                NSLog("HMGEO shot %d%@ offset=%.0f content=%.0f subviews=%d inBand=%d leavesInBand=%d", k, tag,
                      s.contentOffset.y, s.contentSize.height, all, drawn, deep)
                let format = UIGraphicsImageRendererFormat(); format.scale = 1
                let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let drawn2 = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { ctx in
                    window.layer.render(in: ctx.cgContext)
                }
                try? drawn2.jpegData(compressionQuality: 0.6)?.write(to: dir.appendingPathComponent("landing-\(k)\(tag)-layer.jpg"))
            }
        }
    }
    /// Saves the key window as Documents/landing-<name>.jpg.
    static func window(_ name: String) {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first
        else { return }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { ctx in window.layer.render(in: ctx.cgContext) }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? image.jpegData(compressionQuality: 0.6)?.write(to: dir.appendingPathComponent("landing-\(name).jpg"))
        NSLog("HMGEO window shot %@", name)
        // What is drawn at the middle of the screen, top-most first: every view whose frame covers that point.
        let pt = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        var hits: [String] = []
        func walk(_ v: UIView, depth: Int, chainAlpha: CGFloat) {
            let a = chainAlpha * (v.isHidden ? 0 : v.alpha) * CGFloat(v.layer.opacity)
            let r = v.convert(v.bounds, to: window)
            if r.contains(pt) {
                let bg = v.backgroundColor.map { c -> String in var w: CGFloat = 0, al: CGFloat = 0; c.getWhite(&w, alpha: &al); return String(format: "bg%.2f/%.2f", w, al) } ?? "-"
                hits.append(String(format: "%@%@ a=%.2f %@ contents=%@ %@", String(repeating: ".", count: min(depth, 30)),
                                   String(describing: type(of: v)), a, NSCoder.string(for: r), v.layer.contents == nil ? "n" : "Y", bg))
            }
            for c in v.subviews { walk(c, depth: depth + 1, chainAlpha: a) }
        }
        walk(window, depth: 0, chainAlpha: 1)
        for h in hits.suffix(60) { NSLog("HMGEO hit %@", h) }
    }
    static func leafCount(_ s: UIScrollView, band: CGRect) -> Int {
        var count = 0
        func walk(_ v: UIView) {
            for c in v.subviews where !c.isHidden && c.alpha > 0.01 {
                let r = c.convert(c.bounds, to: s)
                guard r.intersects(band) else { continue }
                if c.subviews.isEmpty { count += 1 } else { walk(c) }
            }
        }
        walk(s)
        return count
    }
}
#endif
