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
neighbor instead. A row's first measurement replaces its estimate before it can enter the band, in any pass,
compensated in that same pass (during a flick too, through the context's offset adjustment). A drawn row that
reports a new height, and any change to the set of rows, wait until the gesture or flick ends. A change to the set
of rows reloads the cells: without it every visible cell kept the row it showed at its old index path, so a row
added before the working row left two working rows on screen and a new reply never got a cell. The reload re-binds
cells to each row's own host, so rows keep their state through it (see Row state below).
While following, the same transaction uses the bottom edge as its anchor. The working status is a transcript row,
not part of the composer inset, so thinking updates don't repeatedly resize the viewport. The toolbar keeps the
Thinking sheet reachable while reading older messages ("Show thinking"; the row keeps the name "Hermes is working").
When the keyboard or a bar resizes the viewport, the reading row holds its place like any other change: the composer
growing by 22 pt for the Session activity disclosure moves nothing. Only a row that a pin or Find jump revealed is
then kept inside the band, so a match never ends up under the keyboard that opens right after it. Scrolling or a
jump to the end releases it. No chat reload, foreground event or timer requests a scroll.

| Move that remains | Trigger | Why |
| --- | --- | --- |
| Initial landing | Open a chat | Measure the visible tail and start at the newest message. |
| Jump to end | Send, Latest or tap a chat notification | The person explicitly chose the newest end. |
| Reveal one row | Tap a pin or Find result | Measure and place the requested row. |
| Keep the revealed row in view | The keyboard or a bar resizes the band after a pin or Find reveal, before any scroll | The row he asked for stays visible. Plain reading never does this. |
| Geometry rebase | Row measurement or replacement, stream, Load Earlier, viewport resize | Hold the reading row or the following edge in the same layout pass. This is not a separate scroll. |

The old `settle`, `snap`, `restore` and `rescue` scroll calls are gone. The opt-in `restore` diagnostics bucket
now records the size of a coordinate rebase, not distance jumped on screen.

## Regressions found after the swap, and their causes

- Two "Hermes is working" cells, a reply that never appeared, a working row XCUITest could not hit with the keyboard
  up (six UI tests): the reload after a change to the set of rows had been dropped. Restored.
- The parked row jumping 183 to 876 pt (past 500 pt it leaves the probe's window: "vanished 1312 times"): a viewport
  clamp that ran on every resize for the reading anchor, whose top branch moved the row the wrong way. Each time it
  fired when the Session activity disclosure grew the composer by 22.33 pt about 8.6 s after launch, just after the
  park. The clamp now applies only to a revealed row, with both edges computed from the band.
- testGateA killed with SIGKILL 67 s after its launch: another run installed the app on the same simulator
  (CoreSimulatorBridge install, then installcoordinationd terminating the running app). Not memory: the app's
  phys_footprint stayed under 90 MB (peak 113 MB) through scenario a in three gate runs, against 157 MB (peak
  181 MB) on origin/main, and its RSS plateaued near 500 MB of mostly shared simulator pages.
  `Tests/UI/sim-free.sh` now stops a run that would install over another.

## Row state

The swap cost rows their own state. Each row is SwiftUI inside a hosting controller, and its `@State` lives in that
host. At f0d6553 each cell owned one host: `prepareForReuse` put `EmptyView` in it and `cellForItemAt` built the row
again. A change to the set of rows calls `reloadData()`, and the working row comes and goes with every status change,
so every visible row was rebuilt again and again.

Measured with `HMUIRowStateTests` (`Tests/UI/row-state.sh`, demo mode, Dec 16 2026, same simulator).
`-HMDemoRowState` puts a turn with a tool list (`121t`) and a photo (`122`) above the live turn. `-HMDemoCueDir` sends
the test's events into the live stream: a notice row arrives and the working row leaves. `-HMRowCensus` counts row
state births and photo loads. `--app` ran each revision's prebuilt app; `Tests/UI/row-state-probe.patch` gave f0d6553
and origin/main the same DEBUG hooks.

| Case | f0d6553 | origin/main (lazy stack) | After the fix |
| --- | --- | --- | --- |
| a. Expanded tool list, the set of rows changes | red: collapsed (100.7 to 25.7 pt), six rows moved 29 to 46 pt | not measured: three taps along the label never expanded it | expanded, 0 rows moved |
| b. Question card, a picked option and typed text, the set of rows changes | green | green | dropped |
| c. Photo row, the set of rows changes | red: photo loads 4 to 6, photo row built 4 to 6, tool row 3 to 5 | green: 1 to 1, built 1 to 1 | green: 1 to 1, built 1 to 1 |
| d. Tool list, 6.5 screens away and back | red: collapsed; photo loads 4 to 5 | tool list not measured; photo loads 1 to 1 | expanded, 0 rows moved, photo loads 1 to 1 |
| d. Question card, 6.4 screens away and back | green | green | dropped |
| d. Tool list whose host was let go (`-HMRowKeptLimit 0`) | red: collapsed | not measured | expanded, built again (1 to 3), 0 rows moved |

What was real: the tool list and every other row-local state reset on each change to the set of rows, and every
photo on screen loaded again (twice per change in c). The rows below the collapsed list moved while he read. A row
that scrolled out of the cells came back reset. The question card claim was wrong: `QuestionPanel` is part of the
composer (`composerBox`), not a transcript row, so a reload never touched it. Cases b and d-b were green at f0d6553
and are dropped. On origin/main the test driver could not open the tool list (the row is one accessibility button
there), so the disclosure was not measured on main. Main did keep the loaded photo 6.5 screens away, which is the
same `@State` mechanism, so the fix keeps state at least that far.

### The fix

- One hosting controller per row ID (`TranscriptController.hosts`). Cells only borrow it: `show` binds it in
  `cellForItemAt`, `mount` adds the view and the child controller in `willDisplay`, and `unmount` removes them in
  `didEndDisplaying` unless another cell already took the host over. A reload re-binds cells, not rows.
- The hosts are bounded (`trimHosts`, after each layout pass). Rows within one screen above or below the visible band
  keep theirs: a reload or a short scroll back finds them as they were. Up to 24 rows the person tapped, swiped
  sideways or resized keep theirs at any distance, nearest first. Every other host is let go and its controller
  reused. About three screens of rows plus those hold a host at once, whatever the chat's length.
- `RowStateStore` keeps the disclosure flags (tool list, activity card, Show full message) by row ID, for the life of
  the chat screen. A rebuilt row starts from it, and so does the sizing host that measures it.
- A kept row whose host is let go is marked stale (`TranscriptLayout.remeasure`). It keeps its cached height until
  `measure` builds it again, before it can enter the band, so a state it lost (a folded code block) changes its
  height off screen, compensated in that pass, never on arrival.
- Photo tiles are cached by digest (`NSCache`, 32 MB of decoded pixels), so a row built again shows its photo at once.

### Still lost

- A row more than a screen away that the person never touched is built again on return: a GIF restarts and a wide
  table's sideways scroll starts at the left, unless he scrolled it (that keeps the host). Photos come back from the
  cache while it holds them; past it they load again into their reserved box, which moves nothing.
- Text selection inside a row ends when the row leaves the screen. Not measured on main.
