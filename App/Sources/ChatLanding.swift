import Foundation

/// Where the transcript sits relative to its newest message, and when the list must move to stay there.
/// Kept free of SwiftUI so the Swift suites can test the arithmetic (`Tests/LandingMathTests.swift`).
enum ChatLanding {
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
        var rescue = false
    }

    /// What to do after the geometry changed from `old` to `new`.
    static func step(from old: Geometry?, to new: Geometry, following: Bool, userScrolling: Bool) -> Step {
        guard !userScrolling else { return Step() }
        let gap = gap(new)
        var step = Step()
        if gap < rescuePastEnd { step.rescue = true }
        guard following else { return step }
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
