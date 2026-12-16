import Foundation

/// Where the transcript sits relative to its newest message, and the arithmetic that keeps the reader's place.
/// Kept free of UIKit and SwiftUI so the Swift suites can test it (`Tests/LandingMathTests.swift`).
enum ChatLanding {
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

    /// Prefer the row crossing the top, then its next surviving neighbor, then the one above it.
    static func retainedIndex(count: Int, first: Int, eligible: (Int) -> Bool) -> Int? {
        (first..<count).first(where: eligible) ?? (0..<first).last(where: eligible)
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
