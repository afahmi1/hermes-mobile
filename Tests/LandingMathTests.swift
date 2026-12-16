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

        // A sliver (24 pt) of row 1 shows at the top: it is held by its bottom edge, 24 pt below the band's top.
        let sliver = TranscriptMath.anchor(rows, top: 1000, band: 616)
        check(sliver?.index == 1 && sliver?.bottomEdge == true && sliver?.y == 24, "a sliver is held by its bottom")
        // A row that starts on screen is held by its top edge.
        let starting = TranscriptMath.anchor(rows, top: 1100, band: 616)
        check(starting?.index == 3 && starting?.bottomEdge == false && starting?.y == 58, "a row starting on screen: top edge")
        // A tall row filling the band from above its top is held by its top edge too.
        let tall = TranscriptMath.anchor(rows, top: 1200, band: 616)
        check(tall?.index == 3 && tall?.bottomEdge == false && tall?.y == -42, "a tall row filling the band: top edge")
        // Rows the reader never holds (the Load earlier button) are skipped.
        let skipped = TranscriptMath.anchor(rows, top: 0, band: 616, skip: { $0 == 0 })
        check(skipped?.index == 1 && skipped?.y == 424, "the button row is never the anchor")
        check(TranscriptMath.anchor([], top: 0, band: 616) == nil, "nothing to hold in an empty chat")

        // A photo arriving in a row wholly above the band: everything visible would move by the change, so the offset
        // moves with it (logged on origin/main: 110 -> 286 pt moved every visible row 176 pt).
        check(TranscriptMath.adjustment(row: rows[0], delta: 176, top: 1000, band: 616) == 176, "above the band: follow it")
        // The sliver row held by its bottom edge changes height: the offset moves with it (a catch-up 21 pt shorter).
        check(TranscriptMath.adjustment(row: rows[1], delta: -21, top: 1000, band: 616) == -21, "the held bottom edge stays")
        // A row that starts on screen grows downward: the rows above it and the reader's place stay; no move.
        check(TranscriptMath.adjustment(row: rows[2], delta: 90, top: 1000, band: 616) == 0, "on screen: grows downward")
        check(TranscriptMath.adjustment(row: rows[3], delta: -300, top: 1000, band: 616) == 0, "below the band: no move")
        // A row filling the screen from above the band's top is held by its top: no move.
        check(TranscriptMath.adjustment(row: rows[3], delta: 50, top: 1200, band: 616) == 0, "a filling row keeps its top")
        print("LandingMath: all checks passed")
    }
}
