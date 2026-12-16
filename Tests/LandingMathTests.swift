import Foundation

/// The transcript's place-keeping arithmetic: where "the bottom" is, which row holds the reader's place, and how far
/// the offset moves when a row changes height so that nothing on screen moves (`TranscriptLayout`).
/// Numbers are real readings from the iPhone 18 Pro simulator (header + pinned bar 172 pt, band 616 pt).
@main
struct LandingMathTests {
    static func main() {
        func check(_ ok: Bool, _ what: String) { precondition(ok, what) }

        var thinking = ThinkingReadingPosition()
        check(!thinking.update(.init(offset: 0, content: 800, height: 400)), "a long sheet opens at its top")
        check(!thinking.update(.init(offset: 0, content: 900, height: 400)), "a reader at the top stays there")
        check(!thinking.update(.init(offset: 500, content: 900, height: 400)), "reaching the end arms following")
        check(thinking.update(.init(offset: 500, content: 1020, height: 400)), "fast growth follows")
        check(!thinking.update(.init(offset: 620, content: 1020, height: 400)), "programmatic snap completes")
        check(!thinking.update(.init(offset: 470, content: 1020, height: 400)), "scrolling up releases following")
        check(!thinking.update(.init(offset: 470, content: 1120, height: 400)), "reading survives more text")

        // The UIKit end offset (content 3819, bounds 874, insets 172 top / 86 bottom): 3819 + 86 - 874.
        let endY = ChatLanding.endOffset(content: 3819, bounds: 874, insetTop: 172, insetBottom: 86)
        check(endY == 3031, "end offset 3031, got \(endY)")
        // Content shorter than the band rests at the top (under the header), never above it.
        check(ChatLanding.endOffset(content: 115, bounds: 874, insetTop: 172, insetBottom: 86) == -172, "short chat ends at the top")

        let dragging = TimelineFollow.following.applying(.navigate)
        check(dragging == .navigating, "touch interrupts following")
        check(dragging.applying(.finishNavigation(atEnd: false)) == .reading, "release in history")
        check(dragging.applying(.finishNavigation(atEnd: true)) == .following, "release at end")
        check(TimelineFollow.reading.applying(.finishNavigation(atEnd: true)) == .reading, "ignore programmatic idle")
        check(TimelineFollow.reading.applying(.follow) == .following, "explicit Latest")
        check(TimelineFollow.following.applying(.finishNavigation(atEnd: false)) == .following,
              "a finger lift that never began a gesture changes nothing")
        check(TimelineFollow.reading.applying(.navigate) == .navigating, "a finger in history takes over too")
        check(TimelineFollow.navigating.applying(.read) == .reading, "Load Earlier or a pin jump while dragging reads")
        check(TimelineFollow.navigating.applying(.follow) == .following, "sending while dragging follows the reply")

        // Rows in content coordinates, 12 pt apart, the band's top at y 1000 and 616 pt tall.
        let rows = [CGRect(x: 0, y: 12, width: 393, height: 400), CGRect(x: 0, y: 424, width: 393, height: 600),
                    CGRect(x: 0, y: 1036, width: 393, height: 110), CGRect(x: 0, y: 1158, width: 393, height: 900)]
        check(TranscriptMath.firstIndex(rows, atOrBelow: 0) == 0, "the first row reaches below the top")
        check(TranscriptMath.firstIndex(rows, atOrBelow: 1000) == 1, "row 1 crosses y 1000")
        check(TranscriptMath.firstIndex(rows, atOrBelow: 1030) == 2, "a gap between rows belongs to the next row")
        check(TranscriptMath.firstIndex(rows, atOrBelow: 5000) == 4, "past the end")

        check(TranscriptMath.retainedIndex(count: 4, first: 1, eligible: { _ in true }) == 1,
              "the row crossing the top holds its top edge even if only a sliver is visible")
        check(TranscriptMath.retainedIndex(count: 4, first: 1, eligible: { $0 != 1 }) == 2,
              "if a live row is replaced, hold its next surviving neighbor")
        check(TranscriptMath.retainedIndex(count: 4, first: 3, eligible: { $0 != 3 }) == 2,
              "when the last row vanishes, hold the preceding row")
        check(TranscriptMath.retainedIndex(count: 4, first: 0, eligible: { $0 != 0 }) == 1,
              "Load Earlier is not a reading anchor")
        check(TranscriptMath.retainedIndex(count: 0, first: 0, eligible: { _ in true }) == nil,
              "nothing to hold in an empty chat")
        print("LandingMath: all checks passed")
    }
}
