import Foundation

/// Where the transcript sits relative to its newest message, and the arithmetic that keeps the reader's place.
/// Kept free of UIKit and SwiftUI so the Swift suites can test it (`Tests/LandingMathTests.swift`).
enum ChatLanding {
    /// Within this many points of the end when a gesture ends counts as at the bottom: the list follows new messages.
    static let followZone: CGFloat = 80

    /// The scroll view's own (UIKit) offset that puts the end of the content on the bottom edge of the visible band:
    /// `content + insetBottom - bounds`, never above the top of the content.
    static func endOffset(content: CGFloat, bounds: CGFloat, insetTop: CGFloat, insetBottom: CGFloat) -> CGFloat {
        max(-insetTop, content + insetBottom - bounds)
    }
}

/// The reader's place in the transcript layout, as plain arithmetic on row frames (content coordinates, rows in order).
/// `top` is the content y of the top of the visible band, `band` its height.
enum TranscriptMath {
    /// The first row whose bottom reaches below `y` (binary search).
    static func firstIndex(_ frames: [CGRect], atOrBelow y: CGFloat) -> Int {
        var lo = 0, hi = frames.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if frames[mid].maxY < y { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// A row crossing the top with less than half a band of it showing is held by its bottom edge: when it changes
    /// height (a live reply replaced by its stored copy, a photo arriving) the rows below it, which fill most of the
    /// screen, stay where they are. Any other row is held by its top edge.
    static func holdsBottomEdge(_ row: CGRect, top: CGFloat, band: CGFloat) -> Bool {
        row.minY < top && row.maxY - top < band / 2
    }

    /// The row holding the reader's place: the first one reaching below the top of the band that `skip` allows,
    /// with the edge to hold and that edge's distance below the top of the band.
    static func anchor(_ frames: [CGRect], top: CGFloat, band: CGFloat,
                       skip: (Int) -> Bool = { _ in false }) -> (index: Int, bottomEdge: Bool, y: CGFloat)? {
        guard !frames.isEmpty else { return nil }
        var i = firstIndex(frames, atOrBelow: top + 0.5)
        while i < frames.count, skip(i) { i += 1 }
        if i >= frames.count {
            guard let last = frames.indices.last(where: { !skip($0) }) else { return nil }
            i = last
        }
        let row = frames[i]
        return holdsBottomEdge(row, top: top, band: band) ? (i, true, row.maxY - top) : (i, false, row.minY - top)
    }

    /// How far the offset must move when `row` changes height by `delta`, so that nothing on screen moves:
    /// a row wholly above the band moves everything the reader sees; a row held by its bottom edge too.
    static func adjustment(row: CGRect, delta: CGFloat, top: CGFloat, band: CGFloat) -> CGFloat {
        if row.maxY <= top + 0.5 { return delta }
        return holdsBottomEdge(row, top: top, band: band) ? delta : 0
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

/// Follow growth only when the reader was at the end before the new text arrived.
struct ThinkingReadingPosition {
    struct Viewport: Equatable {
        let offset: CGFloat
        let content: CGFloat
        let height: CGFloat
    }
    private var previous: Viewport?
    private var atEnd = false

    mutating func update(_ view: Viewport) -> Bool {
        defer { previous = view }
        let gap = view.content - view.offset - view.height
        if gap > 12, atEnd, let previous, view.content > previous.content,
           abs(view.offset - previous.offset) < 1 {
            return true
        }
        atEnd = gap <= 12
        return false
    }
}
