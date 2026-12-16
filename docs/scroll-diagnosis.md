# Scroll diagnosis: why the transcript moves by itself

Measured with `Tests/UI/scroll-gate.sh --rev origin/main` (build 92, iPhone 18 Pro simulator, iOS 27.2,
600-turn mixed demo chat). The numbers come from the DEBUG `ScrollProbe` frame logs, not from the `HMGEO`
counters. Full baseline table: [scroll-gate.md](scroll-gate.md).

## Verdict on the lazy-stack hypothesis

Partly right. The motion does come from layout, not from an offset write the app makes during a gesture: the app
made 0 to 1 offset writes while a finger was down in every scenario. But the cause is not only "rows the stack has
not drawn get an estimate". Two layout effects move what is on screen, and the app's movers cannot reach either one
in time:

1. The lazy stack's content size is an estimate that swings by thousands of points as rows are drawn, and UIKit
   clamps the offset whenever the estimate shrinks under it.
2. A row that was already drawn changes height later (a photo arrives, a live reply is replaced by its stored copy),
   and the lazy stack moves every row below it by that change. Nothing compensates in the same frame.

When rows are first drawn while scrolling up through history, the lazy stack itself keeps the visible rows still:
327 frames in scenario a changed the content size, and only 4 of them moved a visible row (all 4 were photo rows).

## 1. The content-size estimate collapses under the offset (rubber band, reversal)

- Scenario d (following a stream at the bottom): 25 frames where the offset sat past the end of the content and
  iOS pulled it back. The content size went 307,907 pt, 295,054, 273,847, 265,011, 257,093 in the first 6 s while
  the real chat is about 146,000 pt. The bottom pin error reached 26,431 pt. This is the rubber band he feels in
  long chats: the list is below its content and springs back.
- Scenarios b, c, e (flick up from the bottom): 11 reversal frames each and single-frame jumps of 4,591 pt (b),
  4,291 pt (c) and 2,975 pt (e). The log names the mover:
  `l -[UIScrollView _adjustContentOffsetIfNecessary] < -[UIScrollView setContentSize:] < SwiftUI.HostingScrollView.updateContext`,
  109,589 to 105,129 at t=8.74 s in scenario b, between two flicks. SwiftUI set a smaller content size and UIKit
  moved the offset 4,460 pt to stay inside it. At t=10.04 s the next frame moved row 106 by 881 pt against the
  flick.
- Why the app could not fix it: the clamp happens inside UIKit's `setContentSize:`. `ChatScroller` saw the result
  a frame later and either did nothing (a finger was down) or landed again (settle, snap, rescue), which is the
  hop-and-return the earlier rounds measured.

## 2. Drawn rows change height and move everything below them

- Scenario a, first run: photos in rows that had just been drawn arrived 0.7 to 1.3 s later, the row went from
  110 pt to 156 to 286 pt, and every visible row below it moved by the difference in one frame: 61, 91, 96 and
  176 pt, mid-flick (t=72.13, 208.48, 223.16, 242.39, 281.44 s). When the growing row was above the top of the
  screen, all visible rows moved. Content size did not change in those frames, so this is not the estimate: it is a
  drawn row changing height with nobody holding the rows on screen.
- `ChatScroller.observeRow` restores the reader's row only after `onGeometryChange` reports it, which is after the
  frame with the jump, and never while a finger is down or a flick is running. The 741 `settle` moves on his phone
  are the after-the-fact corrections.

## 3. The movers themselves

Outside gestures the app wrote the offset 52 (b), 12 (c), 97 (d) and 11 (e) times through SwiftUI
(`HostingScrollView.updateContext` and `HostingScrollView.setContentOffset`, driven by `ScrollPosition.scrollTo`
from `settle`, `snap`, `land`). In c one of them landed while a finger was down and moved the content (I1 = 1).

## Cause, in one line

SwiftUI's lazy stack owns the content size and the row positions, and it changes both without moving the offset to
match. No code outside that layout pass can keep the screen still, so every compensating scroll arrives one frame
late or not at all.

## The fix

The collection view owns the transcript's size and row frames. SwiftUI still renders each message. The layout
measures rows before they enter the viewport and caches heights by row ID and width. Photos reserve a box before
loading. UIKit cell self-sizing is disabled, so the cells cannot change the scroll geometry individually.

Cell frames alone were not enough. The probe caught SwiftUI content moving inside fixed cell frames, as the
navigation bar or home indicator changed each cell's safe area. Each row now uses a hosting controller with no
safe-area regions. The content also stays top-aligned when its measured height differs from the reserved frame.
The long-flick test also caught an async SwiftUI comparison calling `MainActor.assumeIsolated`. Message row
equality now compares an immutable snapshot without touching bindings or the chat model.

A geometry transaction publishes new row frames, the content size and the coordinate rebase before UIKit lays out
the cells. While reading it holds the top of the first visible message. If that row disappears, it holds a surviving
neighbor instead. Height changes for existing rows and changes to the set of rows wait until a gesture or flick ends.
While following, the same transaction uses the bottom edge as its anchor. The working status is a transcript row,
not part of the composer inset, so thinking updates don't repeatedly resize the viewport. The toolbar keeps the
Thinking sheet reachable while reading older messages. When the keyboard or a bar resizes the viewport, the
reading row's anchor keeps it fully on screen: a Find result never ends up under the keyboard. No reload,
foreground event or timer requests a scroll.

| Move that remains | Trigger | Why |
| --- | --- | --- |
| Initial landing | Open a chat | Measure the visible tail and start at the newest message. |
| Jump to end | Send, Latest or tap a chat notification | The person explicitly chose the newest end. |
| Reveal one row | Tap a pin or Find result | Measure and place the requested row. |
| Geometry rebase | Row measurement or replacement, stream, Load Earlier, viewport resize | Hold the reading row or the following edge in the same layout pass. This is not a separate scroll. |

The old `settle`, `snap`, `restore` and `rescue` scroll calls are gone. The opt-in `restore` diagnostics bucket
now records the size of a coordinate rebase, not distance jumped on screen.
