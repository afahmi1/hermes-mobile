import Foundation

/// Where the transcript sits relative to its newest message, and when the list must move to stay there.
/// Kept free of SwiftUI so the Swift suites can test the arithmetic (`Tests/LandingMathTests.swift`).
enum ChatLanding {
    static func restoredOffset(current: CGFloat, measuredTop: CGFloat, savedTop: CGFloat,
                               minimum: CGFloat, maximum: CGFloat) -> CGFloat {
        min(maximum, max(minimum, current + measuredTop - savedTop))
    }

    /// The parts of SwiftUI's `ScrollGeometry` the landing needs. `container` is the visible band between the
    /// header and the message box; `offset` is measured from under the header, so the band starts at
    /// `offset + insetTop`.
    struct Geometry: Equatable {
        var content: CGFloat
        var offset: CGFloat
        var insetTop: CGFloat
        var container: CGFloat
    }

    /// Points from the bottom of the visible band to the end of the content: 0 at the bottom, positive while
    /// reading higher up, negative when the list is parked below its last message.
    ///
    /// Content shorter than the band can't scroll, so resting at the top IS the bottom and reads 0. Using the raw
    /// content height there read a short chat (one message and a running reply) as hundreds of points past its
    /// end, so every layout change fired the past-the-end snap and rescue for as long as the chat stayed short.
    static func gap(_ g: Geometry) -> CGFloat {
        max(g.content, g.container) - (g.offset + g.insetTop + g.container)
    }

    /// The scroll view's own (UIKit) offset that puts the end of the content on the bottom edge of the visible band:
    /// `content + insetBottom - bounds`, never above the top of the content. The same point `gap` reads 0 at, since
    /// `container = bounds - insetTop - insetBottom` and SwiftUI reports the UIKit offset.
    static func endOffset(content: CGFloat, bounds: CGFloat, insetTop: CGFloat, insetBottom: CGFloat) -> CGFloat {
        max(-insetTop, content + insetBottom - bounds)
    }

    /// Lands on the newest message after an open, a reload or a page swap, and keeps landing until the list holds
    /// still there. A lazy list keeps re-measuring rows (estimated heights first, then real ones; the saved copy
    /// replaced by the fresh page), and each re-measure can leave the offset below the new, shorter content. One
    /// scroll can't know the final size, so the settle re-reads the measured size every tick and moves only when the
    /// offset is off the end; it is done after `steadyTicks` readings in a row with the same content at the end,
    /// and gives up after `maxTicks` so it never runs on.
    struct Settler: Equatable {
        static let steadyTicks = 2
        static let maxTicks = 40
        /// Within this many points of the end counts as there (UIKit rounds offsets to pixels).
        static let tolerance: CGFloat = 1

        enum Action: Equatable {
            /// Set the offset to this value now.
            case move(CGFloat)
            /// Already at the end; look again next tick.
            case wait
            /// Two readings in a row agree the list rests on its end, or the time is up.
            case done
        }

        private(set) var ticks = 0
        private(set) var steady = 0
        private var lastContent: CGFloat?

        mutating func observe(content: CGFloat, offset: CGFloat, end: CGFloat) -> Action {
            ticks += 1
            let atEnd = abs(offset - end) <= Self.tolerance
            let sameContent = lastContent.map { abs($0 - content) <= Self.tolerance } ?? false
            lastContent = content
            if atEnd, sameContent { steady += 1 } else { steady = 0 }
            if steady >= Self.steadyTicks { return .done }
            // Out of time: one last move if still off the end (the caller stops after it either way).
            if ticks >= Self.maxTicks { return atEnd ? .done : .move(end) }
            return atEnd ? .wait : .move(end)
        }

        /// No more ticks after this one.
        var finished: Bool { steady >= Self.steadyTicks || ticks >= Self.maxTicks }
    }

    /// Parked this far below the content while following: snap to the measured end.
    static let snapPastEnd: CGFloat = -24
    /// Parked this far below the content with nobody scrolling: land again, following or not.
    static let rescuePastEnd: CGFloat = -120
    /// Within this many points of the end counts as at the bottom: the list follows new messages.
    static let followZone: CGFloat = 80

    struct Step: Equatable {
        /// Scroll to the measured end of the content now.
        var snap = false
        /// The list is lost below its content: run a full landing.
        var restoreReader = false
        var rescue = false
    }

    /// What to do after the geometry changed from `old` to `new`.
    static func step(from old: Geometry?, to new: Geometry, following: Bool, userScrolling: Bool) -> Step {
        guard !userScrolling else { return Step() }
        let gap = gap(new)
        var step = Step()
        guard following else {
            step.restoreReader = gap < rescuePastEnd && old.map { Self.gap($0) >= rescuePastEnd } != false
            return step
        }
        if gap < rescuePastEnd { step.rescue = true }
        if gap < snapPastEnd { step.snap = true }
        // Short of the end inside the follow zone: the lazy list measured its rows after a scroll aimed at their
        // estimated heights, or a scroll used the message box's height from before a queued card appeared. The
        // last lines sit hidden under the box. Further up (a Latest jump still animating) is left alone.
        if gap > 0.5, gap < followZone { step.snap = true }
        // The band itself changed height (the working row or a queued card appeared above the message box, or
        // left; the keyboard): the content didn't move, so the last message slid under the box or a gap opened
        // below it. Following the newest message means it stays on the band's bottom edge.
        if let old, abs(old.container - new.container) > 0.5, abs(gap) > 0.5 { step.snap = true }
        return step
    }
}

enum TimelineFollow: Equatable {
    case following, reading, navigating

    enum Event: Equatable { case navigate, finishNavigation(atEnd: Bool), read, follow }

    func applying(_ event: Event) -> Self {
        switch event {
        case .navigate: return .navigating
        case .finishNavigation(let atEnd):
            guard self == .navigating else { return self }
            return atEnd ? .following : .reading
        case .read: return .reading
        case .follow: return .following
        }
    }
}
