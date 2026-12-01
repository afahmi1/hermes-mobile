# Composer latency on builds 75 and 76

The phone user reported a 4–5 second wait after pressing to transcribe while other work was running. The control they pressed and the destination of the result are still unconfirmed. The simulator experiment measures the portion Prometheus owns once text is ready for insertion.

| Build | Incoming chat deltas/s | Median tap to input change | Median tap to first captured text | Slowest captured text |
| --- | ---: | ---: | ---: | ---: |
| 75 | 0 | 14 ms | 165 ms | 266 ms |
| 76 | 0 | 11 ms | 183 ms | 232 ms |
| 75 | 10.0 | 9 ms | 219 ms | 258 ms |
| 76 | 10.1 | 9 ms | 190 ms | 257 ms |

Each cell contains eight taps. The visible times include simulator frame capture, JPEG encoding and host delivery. The capture delivered approximately 10 frames/s. Differences of a few tens of milliseconds between cells are below one capture interval. These measurements place an upper bound on when glyphs became visible in the fixture.

## Interaction and evidence

- **Keyboard dictation.** The keyboard owns the microphone press and recognition. Prometheus receives the resulting edit through its native UITextView. A third-party keyboard may also leave the app to record and return via the prometheus URL scheme. Recognition, keyboard handoff and foreground restoration on the affected phone remain unmeasured.
- **Record voice.** The attachment menu opens a hold-to-record sheet. Releasing it stages an audio attachment. Sending it starts a separate Mac-side processing path. This cannot account for recognized words appearing directly in an unsent composer.
- **Chat transcript.** Incoming chat deltas update the conversation and compete for main-thread time with editing. The incoming deltas in this experiment traversed the app's normal event handler. Only edits to the composer counted as input results.

Each run used the same 272 synthetic user and assistant rows. All four runs kept a phone turn open and used the same simulator, keyboard state, sample gateway, and tap sequence. The busy runs injected one message delta every 100 ms. The two quiet runs each received the two startup events and no subsequent chat deltas during measurement.

The fixture timestamps touch release, handler entry, UITextViewDelegate entry and exit on the simulator's monotonic clock. A screen capture independently detects the newly inserted magenta glyphs. The first matching frame contains at least 80% of their settled new pixel positions. Python's monotonic clock and CACurrentMediaTime both use the Mac's Mach time base in this simulator. A display link records the longest interval since the preceding trial. The first trial has no preceding interval. The event count is cumulative. No dictated or production text was collected.

Main-thread stack sampling covered eight seconds per cell at a requested 10 ms interval. Build 76 spent 417 of 663 quiet samples in the main run loop's port wait, compared with 285 of 657 under load. The largest Core Animation commit stack rose from 34 to 78 samples. Build 75 showed the same direction under load. The longest busy display-link interval was 119 ms on build 76 and 116 ms on build 75. The median input-change handler duration was 0.3 ms in each cell. The 4–5 second delay was not reproduced.

[Individual trials](trials.csv) and [main-thread sample excerpts](profile.txt).

## Build provenance and reproduction

The simulator builds came from 7d029a1 (75) and c621ac9 (76), checked against CFBundleVersion in both app bundles, using Xcode 27.2 and iOS 26.2 on an iPhone 17 Pro simulator. ChatView.swift, ChatModel.swift and MediaCapture.swift are identical across these release snapshots. Build 76 changed the foreground presence heartbeat from 20 seconds to 4 seconds. It sleeps asynchronously and reports presence through the bridge. A matching number on the clock does not establish a connection to the phone delay. The sample gateway answered locally. Cellular latency, APNs registration, the production bridge and physical keyboard extensions were outside the experiment.

Extract App from each revision into a separate scratch directory. Apply fixture.patch at the root of each extraction with git apply. Build the HermesMobile Debug scheme for iphonesimulator, retaining both app bundles. On a dedicated booted simulator, run capture.py once per bundle and load condition with --sim UDID, --app PATH and --output DIRECTORY. Add --busy for incoming events. The capture requires axe, the macOS sample command, Python, NumPy and Pillow. Trials used the order 75 quiet, 76 quiet, 76 busy, 75 busy. Each run generates its raw timestamps and stack profile. The fixture patch is confined to those scratch builds.
