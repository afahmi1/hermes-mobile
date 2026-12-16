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
| i2_parked_row_lost_frames | frames where a parked row left the probe's window (500 pt past the band): a jump too big to read as drift | 0 |
| i3_reversal_frames | frames where content moved against the gesture | 0 |
| i3_max_unexplained_pt | largest per-frame motion not explained by the finger or iOS's deceleration | 1 pt |
| i4_pin_error_frames | frames while following where the end of the content was off the bottom edge for more than 2 frames | 0 |
| i4_oscillations | direction changes of the offset while following with no touch and no content change, within half a second of the previous pinned move | 0 |
| i5_size_bounces | the offset left the content's range while no finger or flick was pushing it past an edge | 0 |

`i1_layout_writes_touching` and `i5_edge_bounces_allowed` are reported raw and do not fail the gate: the first is
UIKit's own layout compensation (it cancels in the same pass, so it moves nothing), the second is a finger or
flick past a real edge, which is allowed. `long_frames` (frames over 50 ms) and `p99_frame_ms` are reported raw
too: they compare runs on one Mac, but the simulator's timing depends on the Mac's load, so they never fail it.

The gate and `run-ui.sh` call `Tests/UI/sim-free.sh` before installing and stop with exit 4 when another run
drives the simulator. Installing the app kills a running copy: that, not memory, was the SIGKILL that once ended
scenario a mid-flick.

## Numbers

Baseline `origin/main` (0d075bd: the app of build 92, e074f14, plus TestFlight tooling), the gate's probe
applied on top, against the branch's transcript, Dec 16 2026, same simulator, back to back:

| Invariant | Baseline | After (3 runs at `e8fa253`) | Limit |
| --- | --- | --- | --- |
| i1_app_moves_touching | 3 (c) | 0, 0, 0 | 0 |
| i2_parked_drift_pt | 867.33 (e) | 0.0, 0.0, 0.0 | 1 |
| i2_parked_row_lost_frames | 1659 | 0, 0, 0 | 0 |
| i3_reversal_frames | 35 | 0, 0, 0 | 0 |
| i3_max_unexplained_pt | 3107.0 (b) | 0.01, 0.01, 0.01 | 1 |
| i4_pin_error_frames | 12 (d) | 0, 0, 0 | 0 |
| i4_oscillations | 0 | 0, 0, 0 | 0 |
| i5_size_bounces | 13 | 0, 0, 0 | 0 |
| long_frames (raw) | 1765 | 419, 366, 385 | none |
| p99_frame_ms (raw) | 396.1 | 60.9, 61.9, 64.5 | none |

The baseline gate exits 1; the three branch runs exit 0, 0, 0, with two allowed bounces at a real edge each.
Scenario d's peak pin error was 0.01, 22.33 and 0.01 pt: the Session activity disclosure growing the composer,
compensated within the gate's two-frame allowance, with no oscillation. Flicking to the top and back (scenario a)
took 216 to 223 s against 427 s on the baseline. The app's `phys_footprint` stayed at 86 to 89 MB (peak 94 to 113 MB)
through scenario a and near 70 MB elsewhere, against 157 MB (peak 181 MB) on the baseline. RSS sat near 500 MB in
both, most of it the simulator runtime's shared pages.

Baseline per scenario: a: 11 reversal frames, 31 jump frames, 312 pt max; b: 3107 pt single-frame jump at rest,
868 frames with the parked row gone; c: 3 app moves under a finger, 2917 pt jump, 55 jump frames; d: 12 pin
errors up to 1398 pt, 119 of 252 frames over 50 ms; e: 867 pt parked drift after the background round.

The first baseline, Dec 15 on `e074f14` with the analyzer of that day, was red the same way: i1 1, parked drift
1557 pt (e), a 21060 pt single-frame jump at rest in b (the lazy stack's estimate collapsed under the offset and
UIKit clamped it), 31 reversal frames, and in d 13 pin errors and 13 oscillations with an 11926 pt pin error
while the estimate swung from 307,908 to 257,093 pt of a 146,000 pt chat. The oscillation counter has since
required the reversal within half a second of the previous pinned move, which is why today's baseline counts 0.

What the baseline was NOT red on, and what it took: parked drift in the first b/c/e runs was 0 while the flicks
parked near the bottom (rows 101-110), where nothing left re-measures. The park had to move deep into the mixed
history (rows 20,000+, where photos are still arriving) before the drift showed. Flicks had to skip XCUITest's
idle wait (a runtime swizzle in `Tests/UI/Tests/ScrollGateTests.swift`), because that wait includes the whole
deceleration and makes two gestures overlapping a moving list impossible. The simulator has no 120 Hz ProMotion,
so the limits lean on geometry (per-frame positions), not frame timing.

## Regression tests in the full UI suite

`HMUIScrollPlaceTests` holds three tests that read the probe's frames. Red on the baseline: the gate's
`--rev origin/main` build (0d075bd with the probe) left installed, then `xcodebuild test
-only-testing:HMUITests/HMUIScrollPlaceTests` against it, exit 65. Green on the branch: the full `run-ui.sh` at
`e8fa253`, exit 0 (24 tests, the 5 gate scenarios skipped as always).

| Test | Baseline (0d075bd) | Branch (`e8fa253`) |
| --- | --- | --- |
| I2, parked while a reply streams below, then a background round | drift 474.34 pt, lost 530, 22 comparisons | drift 0.0 pt, lost 0, 1252 comparisons |
| I2, parked while the keyboard opens and closes | drift 0.0 pt, lost 6, 966 comparisons | drift 0.0 pt, lost 0, 1088 comparisons |
| I3, repeated flicks through never-drawn history | 0 reversals, 2 unexplained steps, 632 comparisons | 0 reversals, 0 unexplained, 659 comparisons |

The keyboard test also guards the clamp regression on this branch: at `f0a76f0`, before the fix, the parked row
left the probe window 1066 times (16 comparisons) when the Session activity disclosure grew the composer.

The Dec 15 run of the first two tests against `e074f14` failed the same way: the I2 baseline was already back at
the newest edge when the reply started and failed the comparisons floor with four comparisons, an independent
trace that started parked drifted 1600 pt and lost the reading row for 498 samples, and I3 logged two reversal
frames and ten unexplained steps from 595 comparisons.

## Row state

Rows keep their own state since the row-state fix (`docs/scroll-diagnosis.md`, Row state): one hosting controller
per row ID, kept within one screen of the visible band and for up to 24 rows the person touched; disclosure flags in
`RowStateStore`; a stale mark makes a released row measure again before it re-enters the band. The gate's invariants
must not move because of it. `Tests/UI/footprint.sh <udid> <out.tsv>` samples the app's phys_footprint every 3 s
beside a gate run. `Tests/UI/row-state.sh [udid] [--rev <rev> | --app <Hermes.app>]` runs HMUIRowStateTests.

Measured Dec 16 2026 with the row-state fix in (`04dde8f` and `f4bcda7`): four gate runs passed, each with every
invariant at the same value as the table above (i1 0, i2 0.00 pt and 0 lost rows, i3 0 reversals and 0.01 pt, i4 0,
i5 0). The footprint through three of those runs peaked at 90.1, 90.0 and 95.4 MB sampled (process peaks 101.4,
121.8 and 102.5 MB), against 86 to 89 MB before the fix. `row-state.sh` exits 0 on this tree and 65 at `f0d6553`,
where all four row-state tests fail. The full UI suite ran 28 tests: 23 passed, and the 5 gate scenarios are skipped
there because the gate runs them.
