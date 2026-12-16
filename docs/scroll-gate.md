# The scroll gate

`Tests/UI/scroll-gate.sh [udid]` runs the Debug app in demo mode on the one shared simulator and drives the
transcript with real touches: flicks that land mid-deceleration (XCUITest's idle wait is skipped), slow drags
during a stream, and a background/foreground round. It prints one JSON object from `Tests/UI/scroll_gate.py` and
exits non-zero when any limit breaks, a scenario fails, or a scenario has no usable row frame pairs.

The measurements come from a DEBUG display-link probe inside the app (`-HMScrollProbe`, `App/Sources/Views/ScrollProbe.swift`)
that samples every frame: the UIKit offset, content size, insets, touch and deceleration state, the window
position of every row near the visible band, and every `contentOffset` write with who made it (finger, iOS
deceleration, UIKit layout, app code). It also records cell origins so a jump inside a hosted row can be
distinguished from movement of the whole cell. It runs only with the launch argument set; nothing ships in Release.

The long chat is `-HMDemoLong 600 -HMDemoMixed YES`: 600 turns mixing short lines, long Markdown, code blocks,
wide tables, photos that arrive 0.7 to 1.4 s after their row draws, and tool cards. Uniform rows would hide
estimate errors.

## Scenarios

- a. Open at the bottom, flick to the very top through history never drawn, then back down. Flicks come every
  half second while the list is still moving; one reverses direction mid-deceleration.
- b. Parked mid-history while a reply (prose, code, table) streams in below for 20 s, no finger.
- c. Parked mid-history, slow drags both ways while the stream runs.
- d. At the bottom, following the stream for 20 s.
- e. Parked, the app goes to the background while the stream runs, then returns.

## Invariants

| Key | What it counts | Limit |
| --- | --- | --- |
| i1_app_moves_touching | app-made offset writes while a finger is down or a flick runs, that actually moved the content | 0 |
| i2_parked_drift_pt | largest drift of the top visible rows while parked with no touch | 1 pt |
| i3_reversal_frames | frames where content moved against the gesture | 0 |
| i3_max_unexplained_pt | largest per-frame motion not explained by the finger or iOS's deceleration | 1 pt |
| i4_pin_error_frames | frames while following where the end of the content was off the bottom edge for more than 2 frames | 0 |
| i4_oscillations | direction changes of the offset while following with no touch and no content change, within half a second of the previous pinned move | 0 |
| i5_size_bounces | the offset left the content's range while no finger or flick was pushing it past an edge | 0 |

`i1_layout_writes_touching` and `i5_edge_bounces_allowed` are reported raw and do not fail the gate: the first is
UIKit's own layout compensation (it cancels in the same pass, so it moves nothing), the second is a finger or
flick past a real edge, which is allowed.

## Numbers

Baseline `origin/main` (e074f14, build 92), the gate's probe applied on top, Dec 15 2026:

| Invariant | Baseline | After (all 3 runs at `43dbe6b`) | Limit |
| --- | --- | --- | --- |
| i1_app_moves_touching | 1 | 0 | 0 |
| i2_parked_drift_pt | 1557.0 (e) | 0.00 | 1 |
| i3_reversal_frames | 31 | 0 | 0 |
| i3_max_unexplained_pt | 21059.99 (b) | 0.01 | 1 |
| i4_pin_error_frames | 13 (d) | 0 | 0 |
| i4_oscillations | 13 (d) | 0 | 0 |
| i5_size_bounces | 14 | 0 | 0 |

All five XCTest scenarios and the frame analysis passed three times in a row (exits 0, 0, 0).
Each run recorded two allowed bounces at a real edge and zero frames where a parked row was lost.
Scenario d recorded a transient peak pin error of 22.33 pt, with no error beyond the gate's two-frame
allowance and no oscillation.

Baseline details, per scenario: a: 35 jump frames, 176 pt max; b: 21060 pt single-frame jump at rest (the lazy
stack's estimate collapsed under the offset and UIKit clamped it), 227 pt pin error; c: 94 pt parked drift, 12734
pt jump, 25 jump frames; d: 13 pin errors, 13 oscillations, 11926 pt max pin error while the estimate swung from
307,908 to 257,093 pt of a 146,000 pt chat; e: 1557 pt parked drift with 250 frames where the parked row was gone
after the background round.

What the baseline was NOT red on, and what it took: parked drift in the first b/c/e runs was 0 while the flicks
parked near the bottom (rows 101-110), where nothing left re-measures. The park had to move deep into the mixed
history (rows 20,000+, where photos are still arriving) before the drift showed. Flicks had to skip XCUITest's
idle wait (a runtime swizzle in `Tests/UI/Tests/ScrollGateTests.swift`), because that wait includes the whole
deceleration and makes two gestures overlapping a moving list impossible. The simulator has no 120 Hz ProMotion,
so the limits lean on geometry (per-frame positions), not frame timing.

## Regression tests in the full UI suite

The same two tests ran against the instrumented build 92 (`e074f14`) and the replacement transcript.
The baseline XCTest run returned 65, and the full UI suite on the new transcript returned 0.

- I2, parked reading across a streamed reply and foreground return: the baseline was already back at the newest
  edge when the reply started (0.01 pt from the end, with following on). It failed the parked comparisons check
  with four comparisons. An independent baseline trace that started parked drifted 1600 pt in window coordinates
  and lost the reading row for 498 samples. The replacement held the parked row with 0.00 pt drift and no lost rows
  across 1322 comparisons.
- I3, repeated flicks through history: the baseline logged two reversal frames and ten unexplained steps from
  595 comparisons. The replacement logged zero for both from 637 comparisons.
