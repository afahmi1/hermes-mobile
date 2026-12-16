# Testing: what to run, and how to use the simulator

This is how changes to Prometheus are checked before they merge. It exists because one week of work left 29
simulators and 71 GB on a laptop: nearly every task had made its own.

## Before a merge

Run the bridge, Swift and UI suites on the commit you intend to merge, and check the exit codes (don't pipe them away):

```bash
source Bridge/hermes-python.sh && hermes_python && (cd Tests && "$PY" -m unittest discover -p 'test_*.py')
udid="$(Tests/qa-sim.sh)"
bash Tests/run-swift.sh "$udid"
bash Tests/UI/run-ui.sh "$udid"
```

Rerun a timeout on its own before calling it a failure. If remote `main` moved while you worked, merge it and run
again: the tree that merges must be the tree that passed.

For share-extension changes, run `bash Tests/ShareSheetUI/run.sh`. It shares a generated image from a
fixture app into a test chat, adds a message, and checks the destination, text and image file in the
saved share. It uses a separate simulator app group and prints the path to the XCTest results.

Scroll changes are checked by `bash Tests/UI/scroll-gate.sh "$udid"`: one JSON object with a number per
invariant, non-zero exit when one breaks. The numbers and the baseline live in [scroll-gate.md](scroll-gate.md).

## One simulator, shared

- The project has one simulator, named **Prometheus QA**. `Tests/qa-sim.sh` prints its UDID and creates it the
  first time. Use that UDID for every build, suite and UI check.
- Do not create a simulator for a task. A second one is justified only when two builds must be on screen at the
  same moment, and it is deleted in the same session that made it.
- `Tests/qa-sim.sh --erase` wipes it when it grows (a few GB of installs and recordings is normal, tens is not).
  `Tests/qa-sim.sh --extras` lists leftovers from older sessions; delete them with `xcrun simctl delete <udid>`.
- Build output goes in one derived-data folder per session, removed when the work merges.

## Batch the checks

A simulator run is slow (boot, install, launch, record) and each one is a chance for the tooling to fail, so do
the most with the fewest runs.

1. **Prove it without the simulator first.** Scroll arithmetic, the follow state machine, the reading anchor, the
   silence rule and the diagnostics counters are plain Swift or Python on purpose (`ChatLanding.swift`,
   `ScrollDiagnostics.swift`, `bridge_silence.py`). A change that can be shown there needs no UI run.
2. **Decide what the UI run must show before starting it**, then build once, install once and check everything
   in that one session. Rebuilding per check is the waste.
3. **Compare old and new back to back on the same simulator**, with the same script, not on two simulators.
4. **Read the app's own log before recording video.** `-HMLogGeo YES` prints every row position and every
   app-made scroll (`HMGEO ...`). The log found the 21 pt catch-up drift that two rounds of video analysis had
   only counted.
5. Three to five trials of one scenario are enough to tell a fix from noise. If two trials disagree, read the
   log of each instead of running ten more.

## Tooling traps (each one cost a session)

- **A leftover recorder blocks every later recording.** `simctl io recordVideo` that is not stopped keeps the
  simulator's recorder, and the next one fails with "A recording is already in progress" while writing no file.
  Stop the recorder in a `finally`/`trap`, and check with `pgrep -fl recordVideo` before recording.
- **`axe` can quarantine input** after a failed gesture ("Device input is quarantined"). Delete the
  `*.quarantine.json` file it names, then retry.
- **zsh: never name a loop variable `path`.** It is tied to `PATH`, and every command after it is "not found".
- **Someone else may push to your branch or merge to `main` while you work.** Fetch before you push, and compare
  trees (`git rev-parse <a>^{tree}`) instead of assuming.
- **Two runs on one simulator kill each other's app.** Installing the app terminates a running copy of it, so a
  run that installs while another drives the simulator ends that run's app mid-gesture: "Test crashed with signal
  kill", and the simulator log shows CoreSimulatorBridge installing, then installcoordinationd terminating the app.
  `run-ui.sh` and `scroll-gate.sh` call `Tests/UI/sim-free.sh` before installing and stop with exit 4 when another
  `xcodebuild test` or `simctl install` holds the simulator. Kill orphans from a killed run before retrying.
- **RSS is not the app's memory.** A simulator app's RSS counts the shared runtime pages: the 600-turn demo sits
  near 500 MB RSS with a `phys_footprint` under 90 MB (`footprint <pid>`), which is the number iOS limits.
- The demo fixtures are the only data a simulator run may use: `-HMDemo 1`, never a signed-in chat.

## What the simulator cannot tell you

Feel on a real phone. A simulator has no ProMotion, no real touch and no memory pressure. After a scroll change
ships to TestFlight, read what the phone itself measured:

```bash
python3 Bridge/bridge_diagnostics.py
```

It reports, per build: scroll gestures, unexplained jumps per 100 gestures, app scrolls during a gesture (should be
0), the size of geometry changes that held the reader's row still, how often that row was replaced,
and iOS's own scroll-hitch ratio. The phone sends it only while Settings > Diagnostics > "Share scroll diagnostics
with your Mac" is on (off by default in TestFlight and App Store builds). See PRIVACY.md.
