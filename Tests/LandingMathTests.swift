import Foundation

/// The chat's landing arithmetic: where "the bottom" is and when the list must move to stay on the newest message.
/// Numbers are real `-HMLogGeo 1` readings from the iPhone 17 Pro simulator (header + pinned bar 172 pt).
@main
struct LandingMathTests {
    static func main() {
        typealias G = ChatLanding.Geometry
        func check(_ ok: Bool, _ what: String) { precondition(ok, what) }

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
        check(ChatLanding.step(from: nil, to: lost, following: false, userScrolling: false) == .init(snap: false, rescue: true),
              "not following: only the rescue")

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
        print("LandingMath: all checks passed")
    }
}
