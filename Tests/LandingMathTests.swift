import Foundation

/// The chat's landing arithmetic: where "the bottom" is and when the list must move to stay on the newest message.
/// Numbers are real `-HMLogGeo 1` readings from the iPhone 17 Pro simulator (header + pinned bar 172 pt).
@main
struct LandingMathTests {
    static func main() {
        typealias G = ChatLanding.Geometry
        func check(_ ok: Bool, _ what: String) { precondition(ok, what) }

        struct Row: Identifiable { let id: String }
        let rows = ["one", "two", "three", "four"].map(Row.init)
        let held = HeldEagerTail(items: rows, start: 2)
        let appended = rows + [Row(id: "five")]
        check(held.start(in: appended) == 2, "append preserves the held group")
        let prepended = [Row(id: "earlier")] + appended
        check(held.start(in: prepended) == 3, "prepend follows the held ID")
        var replaced = [Row(id: "older")] + prepended
        replaced[4] = Row(id: "stored")
        check(held.start(in: replaced) == 4, "replacement and prepend recover from the end")
        check(held.start(in: replaced + [Row(id: "six")]) == 4, "replacement becomes the new anchor")

        var thinking = ThinkingReadingPosition()
        check(!thinking.update(.init(offset: 0, content: 800, height: 400)), "a long sheet opens at its top")
        check(!thinking.update(.init(offset: 0, content: 900, height: 400)), "a reader at the top stays there")
        check(!thinking.update(.init(offset: 500, content: 900, height: 400)), "reaching the end arms following")
        check(thinking.update(.init(offset: 500, content: 1020, height: 400)), "fast growth follows")
        check(!thinking.update(.init(offset: 620, content: 1020, height: 400)), "programmatic snap completes")
        check(!thinking.update(.init(offset: 470, content: 1020, height: 400)), "scrolling up releases following")
        check(!thinking.update(.init(offset: 470, content: 1120, height: 400)), "reading survives more text")

        // A long chat resting on its last message reads 0 (logged: content 19218, offset 18430, band 616).
        let long = G(content: 19218, offset: 18430, insetTop: 172, container: 616)
        check(ChatLanding.gap(long) == 0, "long chat at the bottom reads 0, got \(ChatLanding.gap(long))")
        // Reading 300 pt higher up.
        check(ChatLanding.gap(G(content: 19218, offset: 18130, insetTop: 172, container: 616)) == 300, "reading up")
        // The saved copy replaced by a much shorter fresh page: the offset stays where the long copy ended
        // (logged: content 649, offset 14201, band 538).
        let lost = G(content: 649, offset: 14201, insetTop: 172, container: 538)
        check(ChatLanding.gap(lost) < -10_000, "parked far below a short fresh page")

        // Short content (one message and a running reply, the reported screen): resting at the top is the bottom.
        let short = G(content: 448, offset: -172, insetTop: 172, container: 538)
        check(ChatLanding.gap(short) == 0, "short chat at rest reads 0, got \(ChatLanding.gap(short))")
        // ...even when it is far shorter than the band.
        let tiny = G(content: 115, offset: -172, insetTop: 172, container: 616)
        check(ChatLanding.gap(tiny) == 0, "tiny chat reads 0")
        // A short chat that rests still never snaps or lands again, however its rows change.
        for content: CGFloat in [115, 300, 448, 537] {
            let g = G(content: content, offset: -172, insetTop: 172, container: 538)
            let step = ChatLanding.step(from: short, to: g, following: true, userScrolling: false)
            check(step == ChatLanding.Step(), "short chat (content \(content)) must stay put, got \(step)")
        }
        // But a short chat parked below itself (a scroll aimed at the old long copy) is still rescued.
        let rescued = ChatLanding.step(from: nil, to: lost, following: true, userScrolling: false)
        check(rescued.snap && rescued.rescue, "lost below a short page: snap and land")
        check(!ChatLanding.step(from: nil, to: lost, following: true, userScrolling: true).snap, "never fight a finger")
        check(ChatLanding.step(from: nil, to: lost, following: false, userScrolling: false) == .init(restoreReader: true),
              "reading history: never land at the end")

        // The working row and a queued card appearing above the message box shrink the band by their height
        // (logged: insetBottom 86 -> 164, band 616 -> 538). The content stays put, so the last 78 pt slide under
        // the box: following, the list must snap back to the end.
        let landed = G(content: 15071, offset: 14283, insetTop: 172, container: 616)
        check(ChatLanding.gap(landed) == 0, "landed before the card")
        let covered = G(content: 15071, offset: 14283, insetTop: 172, container: 538)
        check(ChatLanding.gap(covered) == 78, "the card hides 78 pt")
        check(ChatLanding.step(from: landed, to: covered, following: true, userScrolling: false).snap,
              "accessory appeared: snap to the end")
        // The row leaving again opens a gap below the last message: snap too.
        let withRow = G(content: 15071, offset: 14361, insetTop: 172, container: 538)
        let opened = G(content: 15071, offset: 14361, insetTop: 172, container: 616)
        check(ChatLanding.gap(withRow) == 0 && ChatLanding.gap(opened) == -78, "band grew past the end")
        check(ChatLanding.step(from: withRow, to: opened, following: true, userScrolling: false).snap,
              "accessory left: snap to the end")
        // A reader higher up is never moved by the accessory.
        let reading = G(content: 15071, offset: 9000, insetTop: 172, container: 616)
        let readingCovered = G(content: 15071, offset: 9000, insetTop: 172, container: 538)
        check(ChatLanding.step(from: reading, to: readingCovered, following: false, userScrolling: false) == .init(),
              "reading: the accessory never scrolls you")
        // A short chat whose band shrinks stays put: there is nothing to scroll.
        let shortCovered = G(content: 448, offset: -172, insetTop: 172, container: 460)
        check(ChatLanding.step(from: short, to: shortCovered, following: true, userScrolling: false) == .init(),
              "short chat, accessory appeared: nothing to scroll")
        // Already exactly on the end after the band changed (SwiftUI moved it itself): no extra scroll.
        let followed = G(content: 15071, offset: 14361, insetTop: 172, container: 538)
        check(ChatLanding.step(from: landed, to: followed, following: true, userScrolling: false) == .init(),
              "already at the end: no extra scroll")
        // Landed short of the end inside the follow zone (logged: a scroll that used the box's height from before
        // the queued card, gap 55): the last lines are under the box, so snap. Never while a finger is on it.
        let short55 = G(content: 14909, offset: 14144, insetTop: 172, container: 538)
        check(ChatLanding.gap(short55) == 55, "55 pt short")
        check(ChatLanding.step(from: short55, to: short55, following: true, userScrolling: false).snap, "short of the end: snap")
        check(ChatLanding.step(from: short55, to: short55, following: true, userScrolling: true) == .init(), "finger down: leave it")
        check(ChatLanding.step(from: short55, to: short55, following: false, userScrolling: false) == .init(), "reading: leave it")
        // Further up than the follow zone with the band unchanged (a Latest jump still animating): leave it.
        let midJump = G(content: 15071, offset: 13900, insetTop: 172, container: 616)
        check(ChatLanding.step(from: landed, to: midJump, following: true, userScrolling: false) == .init(),
              "an animating jump is not cut short")

        // The UIKit end offset agrees with the gap formula: offset there reads gap 0 (logged on the simulator:
        // content 3819, bounds 874, insets 172 top / 86 bottom; container = 874 - 172 - 86 = 616).
        let endY = ChatLanding.endOffset(content: 3819, bounds: 874, insetTop: 172, insetBottom: 86)
        check(endY == 3031, "end offset 3031, got \(endY)")
        check(ChatLanding.gap(G(content: 3819, offset: endY, insetTop: 172, container: 616)) == 0, "end offset reads gap 0")
        // Content shorter than the band rests at the top (under the header), never above it.
        check(ChatLanding.endOffset(content: 115, bounds: 874, insetTop: 172, insetBottom: 86) == -172, "short chat ends at the top")

        // Settling: the logged swap that parked build 71 (content 4991 -> 1282 with the offset left at 4203).
        typealias S = ChatLanding.Settler
        var settle = S()
        let shrunkEnd = ChatLanding.endOffset(content: 1282, bounds: 874, insetTop: 172, insetBottom: 114)
        check(settle.observe(content: 1282, offset: 4203, end: shrunkEnd) == .move(shrunkEnd), "parked below: move to the end")
        // Rows measure themselves again on the next tick (content grows back): move again, not done.
        let grownEnd = ChatLanding.endOffset(content: 4219, bounds: 874, insetTop: 172, insetBottom: 114)
        check(settle.observe(content: 4219, offset: shrunkEnd, end: grownEnd) == .move(grownEnd), "content changed: follow it")
        // At the end with the same content: wait once, then done (two readings in a row agree).
        check(settle.observe(content: 4219, offset: grownEnd, end: grownEnd) == .wait, "first steady reading waits")
        check(settle.observe(content: 4219, offset: grownEnd, end: grownEnd) == .done, "second steady reading is done")
        check(settle.finished, "finished after two steady readings")
        // A content change between steady readings starts the count over.
        var restart = S()
        _ = restart.observe(content: 2000, offset: 1000, end: 1000)
        _ = restart.observe(content: 2000, offset: 1000, end: 1000)
        check(restart.observe(content: 2100, offset: 1100, end: 1100) == .wait, "content changed: not yet done")
        check(!restart.finished, "a change resets the steady count")
        // Half a pixel off counts as on the end (UIKit rounds offsets).
        var round = S()
        check(round.observe(content: 2000, offset: 999.5, end: 1000) == .wait, "within tolerance")
        // Bounded: a list that never holds still stops after maxTicks, with one last move.
        var restless = S()
        var last = S.Action.wait
        for i in 0..<S.maxTicks { last = restless.observe(content: CGFloat(2000 + i * 10), offset: 0, end: 500) }
        check(restless.finished && last == .move(500), "gives up after maxTicks with a final move")
        check(ChatLanding.restoredOffset(current: 500, measuredTop: 24, savedTop: -16,
                                         minimum: 0, maximum: 1000) == 540, "restore partial row")
        check(ChatLanding.restoredOffset(current: 20, measuredTop: -90, savedTop: -10,
                                         minimum: -12, maximum: 1000) == -12, "clamp at inset")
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
        // The reader's place: the edge of the top row nearer what they are looking at.
        let sliver = ReadingAnchor.capture(row: "283", top: -400, bottom: 50, viewport: 560)
        check(sliver.edge == .bottom && sliver.position == 50, "a sliver of a tall row is pinned by its bottom")
        let filling = ReadingAnchor.capture(row: "9", top: -40, bottom: 500, viewport: 560)
        check(filling.edge == .top && filling.position == -40, "a row filling the screen is pinned by its top")
        let below = ReadingAnchor.capture(row: "1", top: 12, bottom: 90, viewport: 560)
        check(below.edge == .top, "a row that starts on screen is pinned by its top")
        // The catch-up from the recording: the sliver row got 21 pt shorter. Pinned by its bottom, the offset
        // moves with it and the rows below don't; pinned by its top, nothing would have been restored.
        let after = (top: CGFloat(-400), bottom: CGFloat(29))
        check(ChatLanding.restoredOffset(current: 6910, measuredTop: sliver.measured(top: after.top, bottom: after.bottom),
                                         savedTop: sliver.position, minimum: -172, maximum: 20000) == 6889,
              "a shrinking sliver moves the offset by the change")
        check(ReadingAnchor(row: "283", edge: .top, position: -400).measured(top: after.top, bottom: after.bottom) == -400,
              "the top edge alone can't see that change")
        // The keyboard is up: three rows fill a 215 pt band and count as one drawn view. Not a blank landing.
        check(!ChatLanding.shouldRescroll(drawn: 1, band: 215, scrollable: 1100, spent: 0),
              "a short band is never re-scrolled for looking empty")
        check(ChatLanding.shouldRescroll(drawn: 1, band: 560, scrollable: 1100, spent: 0),
              "a blank full-height landing is re-scrolled")
        check(!ChatLanding.shouldRescroll(drawn: 9, band: 560, scrollable: 1100, spent: 0), "a drawn landing is left alone")
        check(!ChatLanding.shouldRescroll(drawn: 1, band: 560, scrollable: 1100, spent: ChatLanding.rescrollBudget),
              "the budget for one content size runs out")
        check(!ChatLanding.shouldRescroll(drawn: 1, band: 560, scrollable: 20, spent: 0), "a chat that fits has nothing to draw")
        print("LandingMath: all checks passed")
    }
}
