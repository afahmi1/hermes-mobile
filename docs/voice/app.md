# Voice mode: the app half

The app half of [CONTRACT.md](CONTRACT.md): the voice core (part 1) and the screens (part 2, "Screens" below).
Code is in `App/Sources/Voice/` (host-testable), `App/Sources/Voice/Device/` (needs a phone) and the views in
`App/Sources/Views/Voice*.swift`.

## Types and how they fit

```
VoiceMode     (@MainActor @Observable, owned by ChatScreen: download question, notice, feedback target)
  └─ VoiceSession
VoiceSession  (@MainActor @Observable state machine; VoiceSession.swift + VoiceSessionPlayback.swift)
  state: idle | preparing(progress) | listening | hearing(partial) | sending(text) | waiting
         | speaking(caption, utteranceID) | paused | failed(message)
  ├─ VoiceRecognizer   FluidVoiceRecognizer (device) · ScriptedVoiceRecognizer (tests, demo)
  ├─ VoiceAudio        VoiceAudioEngine (device) · DemoVoiceAudio (demo) · FakeAudio (tests)
  ├─ VoiceTransport    API, in VoiceAPI.swift (the contract's routes) · FakeTransport (tests)
  ├─ VoiceChat         ChatModel, in VoiceChatAdapter.swift (its normal send, steer and stop)
  ├─ VoiceClock        SystemVoiceClock · ManualClock (tests)
  └─ textPass          VoiceTextPass: Zone's TextStyle.formal with the personal words
```

- Hands-free (default): the engine's tap sends 16 kHz mono samples to the recognizer. It reports
  `speechStarted`, one `activity` frame per 256 ms of VAD, and `partial` text. `VoiceEndpointTracker`
  counts from the last voiced frame. The complete/trailing silence holds are Quick 600/1400 ms,
  Natural 1100/2200 ms (default), and Patient 1800/3500 ms. Resuming speech restarts the hold; a turn
  ends at 30 s at most. Send now skips the hold. The session calls `finishUtterance()` and gets
  `.final(text)`; empty text doesn't send.
- Hold to talk: the shared engine still handles duplex audio, but the recognizer gets mic samples only
  during a press. Release closes that input before requesting a final, with no endpoint timer or acoustic
  talk-over gate. A short press with no words sends nothing. Pressing during playback cuts the audio
  first. A cancelled press or leaving the app discards a still-held take.
- Final text: `textPass` (personal vocabulary), then `VoiceEchoGuard` against `VoiceSpokenMemory` (what
  played up to 3 s before he started), then `VoiceIntent.classify`: stop speech, end voice mode, stop the
  task, spoken steer, or new voice turn.
- Speaking: `VoiceFrameParser` reads the audio stream; `sentence_start` marks an utterance in the player and
  PCM is queued. `VoicePlaybackLedger` names the utterance playing and the ms played; a 100 ms tick turns
  that into captions and notices when playback drains. A player that conforms to `VoicePlaybackReporting`
  reports each piece start and drain in order via `onPlayback` instead, so no caption is skipped by a late tick.
  Both players do: the demo's from its PCM timeline, the device engine from `AVAudioPlayerNode`'s played-back
  callbacks, hopped to the main queue in order (part 2; not tested on a device).
- `VoiceSession.onTransition` is called with every state change, in order; tests use it instead of polling.
- Barge-in: `VoiceBargeGate` ducks the player to half gain on the first voiced frame during playback. A cut
  requires another 300 ms of voiced audio within 1.5 s and recognizable words unlike the reply. VAD alone
  cannot tell speaker bleed from the person speaking, so unconfirmed sound never zeros the player or cuts the queue.
  On confirmation, drop the queue, call `barge` once and ignore audio until `flushed`. An explicit stop phrase
  still cuts playback even if it is too short to confirm through the gate. Stop speaking uses the same
  path by touch. It does not cancel the running text turn.
- Interruptions: `VoiceAudioEvent`s go through Zone's `InterruptionPolicy`: pause, then resume on iOS's hint
  or when the app comes back (`appBecameActive()`); 30 minutes held ends voice mode.
- The speech service going away (503 on create, `end` on the stream, 404) ends voice mode with a notice.
  It never touches the chat: a running turn carries on as text.
- Feedback: `feedback(.misheard)` and `repeatLast()` (`repeat`, then the reply again through `say`).
- Entry: `VoiceMode.app()` and `VoiceSession.make(chat:)` (VoiceSessionFactory.swift), shown only when
  `BridgeCapabilities.voice`. The microphone is asked before the models load, so a no costs no download.
- The session also has `micMuted` (`setMicMuted`: no samples, no recognizer events, replies still play),
  `inputLevel` (RMS from -50 to -10 dBFS on 0...1, set on the tick; voice activity stands in when no samples come),
  `failure` (microphone, speech service, models, other) and the chosen voice and tone (Settings › Voice).

Wire changes outside `Voice/`: `startRun(voiceSession:)` and `followUp(…spoken:)` in API.swift add their
key only when set; `PendingSend.voiceSession` and `Outgoing.spoken` persist them; `ChatModel.send(…voiceSession:)`
and `enqueue(…spoken:)` pass them on; `BridgeCapabilities.voice` reads `voice_v1`.

## Screens

- Entry: the send slot shows the voice control (a waveform in the send glyph's circle) while the draft is empty and
  the bridge lists `voice_v1`, so it replaces a disabled Send or Queue. ChatScreen asks for capabilities on open,
  when the gateway comes back and when the app comes to the front. No capability, no control.
- First start: an alert says what downloads and its size before anything does (about 230 MB: Parakeet EOU at 160 ms,
  compiled, about 225 MB, plus Silero VAD about 1 MB, summed from the Hugging Face file listings, not measured on a
  phone). The bar then shows the download's percent of that size with Cancel; Cancel leaves no failure behind.
- The voice bar takes the input row's place only: questions, the outbox and other trays above it stay, and the
  transcript stays scrollable and keeps updating. Two rows of fixed height so the transcript never jumps while he
  talks: the words (his partial words, the caption being spoken, or one line about the state) and the controls
  (status with the live level meter, primary control, mic switch in Hands-free, "type instead", End). The
  primary control sends the current words or stops spoken playback; in Hold to talk it opens the mic for the
  press. During a hands-free pause the status reads "Sending soon" and a thin bar drains towards the current
  endpoint. Speech clears the drain and the next pause starts fresh. At standard text sizes the caption has up to
  three lines without increasing the bar height. "Say that again" and "Sounded wrong" sit
  beside the words while a reply plays and until his next words go out. The keyboard goes down at start; the
  keyboard control ends voice mode and brings the message box back with the keyboard up.
- Failures end voice mode and leave one line above the message box: Settings for the microphone, Try again for the
  models, nothing for a missing speech service ("Typing works as usual."). A call pauses with the reason.
- Leaving the chat ends voice mode (ChatScreen owns `VoiceMode`, so rows and status changes never reset it).
- Settings › Voice: Talk mode and Wait before replying (Hands-free only) are read at session start, as are voice
  (female, male) and tone (sent only once chosen). Personal words go over Zone's
  vocabulary file; the speech model's size with Delete; the models' attribution; local output test and optional
  Mac diagnostics.
- Accessibility: one status element (state as label, the words as value, updates frequently); every control has a
  label, value or hint; an announcement when voice mode ends, none while the microphone is open (VoiceOver's own
  speech is not echo-cancelled and could be heard as his words). The words row grows to five lines at the
  accessibility sizes and the controls stack. Reduce Motion stills the meter and shows only the static "Sending soon"
  status, with no drain. VoiceOver never sees the drain's ticks; in Hold to talk, double-tap "Start talking" and then "Send".
- Snapshots: `Tests/UI/voice-snapshots.sh [dir]` renders every bar state and the failure lines, light and dark, at
  375 and 440 pt, on Mac Catalyst (no simulator). Catalyst ignores Dynamic Type, so it renders no AX sizes.

## Simulator demo

Debug builds launched with `-HMDemo 1 -HMDemoVoice 1`: the demo bridge lists `voice_v1`, answers every voice
route and serves the shared fixture (rebuilt in code, checked byte-identical to `stream.bin`): turn_a's reply
after the first voice turn, turn_b's cut-off reply after the second. `VoiceSession.make` then uses
`ScriptedVoiceRecognizer` driven by `VoiceDemoScript` (two lines, said after 1.5 s and 2 s of listening) and
`DemoVoiceAudio`, which plays silently, paced by the PCM (24 kHz s16le; `playbackSpeed` speeds it up for tests). `-HMDemoVoiceDown 1` makes create answer 503.
The UI tests add `-HMDemoVoiceSlow N` (play N times slower so a caption stays up), `-HMDemoVoiceBarge 1` (the second
line talks over the reply, paced to its slowdown) and `-HMDemoVoiceFirstRun 1` (models count as missing, so the download question
shows). `-HMDemoVoiceScenario pause|send-now|stop-speaking` runs the voice handoff fixtures. Selecting Hold to talk
in Settings makes the demo say one line only while the control is pressed. These voice flags exist only in Debug
builds and the host tests (`-D HM_VOICE_DEMO`); a Release build carries none.
The old voice-recorder screenshot hook, which also used `-HMDemoVoice`, is now `-HMDemoRecorder 1`.
`Tests/VoiceDemoTests.swift` runs this path on the host.

Sample Mode's server starts over on each app launch and reuses row IDs. The app uses that server for its sample
transcript instead of reading or writing a disk snapshot that could mix rows from different launches. Real gateway
transcripts keep the disk cache.

## Real playback check and diagnostics

- **Play test sound** works without a bridge or speech models. It asks for mic permission so it can open the
  same `.playAndRecord`/`.voiceChat` session with voice processing on, but does not use mic samples. After the
  playback clock starts moving, it sends a one-second 440 Hz tone through the same 24 kHz PCM decoder and player.
  It reports the route and volume after the player finishes, or reports that the graph/route did not finish.
- To verify the real reply path on Prometheus QA, use a scratch bridge with a fake gateway and real
  PrometheusVoice on OS-assigned loopback ports (the same setup as `Tools/voice/verify_bridge_real.py`). Use only
  scratch Hermes, phone state and speech data. Launch Debug with the scratch `HMServer` and `HMToken` in the
  environment, `-HMOpenChat default/<scratch-chat> -HMOpenChatAfter 1200 -HMNoWhatsNew 1` and
  `-HMVoiceProbeUtterance "Check scratch playback."`. Do not set `-HMDemo`. The hook starts voice when the
  bridge advertises it and replaces only recognition with one scripted final. Grant simulator microphone access
  for the real engine. Look for `HMVoice` lines in the app log: stream bytes, frame kinds, decoded PCM, scheduled
  samples and played-back callbacks, engine state/configuration, routes and gain changes with reasons.
- On iOS 27.2 QA, the original graph got an I/O configuration change just after voice processing started.
  The stream returned 200 and all nine PCM buffers decoded and scheduled at full gain, but none had a
  played-back callback. Reconnecting player → mixer → output after configuration changes yielded nine callbacks
  for the same reply. The simulator reports Speaker/MicrophoneBuiltIn, not a physical earpiece or real acoustic
  echo. It proves graph playback, not what was audible on the iPhone or what caused build 94 to be silent there.
- Turn on **Share voice diagnostics with your Mac** before starting a session. It is off by default. The app
  posts only to its signed-in bridge, `POST /m/diagnostics/voice`, on background and on session end. A final
  report replaces the earlier checkpoint with the same random report ID. The bridge stores one JSON line per
  session in its `diagnostics/voice.jsonl` (0600, bounded retention). The upload is best effort. A Mac with an
  older bridge may not accept it. Read it with `python3 Bridge/bridge_diagnostics.py --kind voice` or add
  `--path <scratch-state>/diagnostics/voice.jsonl` for a scratch run.
- The row has stream bytes, counts by frame kind, received/scheduled/played PCM ms, stopped-engine drops,
  engine starts/configuration changes/interruptions, fixed error categories, input/output port types at start
  and the latest route changes, and system output volume. The gate's mute/unmute counts and muted ms measure
  time at reduced gain, not silence; barges count cut requests. `played_ms` counts live-queue played-back callbacks,
  not partial progress or explicitly flushed buffers. A callback does not prove the route was audible. No transcripts,
  audio, device/port names or chat identifiers are sent.

## What came from Zone

`App/Packages/ZoneCoreVoice` vendors PersonalVocabulary, PersonalWordMatcher, TextStyle (with
SpokenFormatting and TextJoiner) and InterruptionPolicy, without word lists; see its `VENDORED.md`.
Adapted, not copied: `VoiceAudioEngine` (Zone's `AudioCaptureEngine`: tap, 16 kHz conversion, 0 Hz retry
on route change, stall watch) and `VoiceModelStore` (Zone's `ModelProvisioner`: Application Support,
excluded from backup, free-space check). FluidAudio 0.17.7 is the version Zone pins.

## Not tested on a device

- Echo cancellation quality of voice processing on the shared engine (speaker, earpiece, Bluetooth).
- End-of-speech accuracy: VAD threshold 0.5, 256 ms frames, all three reply paces in real rooms.
- Recognition accuracy (Parakeet EOU 120M), and the vocabulary pass with UITextChecker as the dictionary.
- Model download size and time (500 MB assumed for the space check), resume, first compile and load time.
- CPU-only inference speed, battery and heat.
- Memory with both models loaded.
- Background and lock-screen behavior (`audio` mode, models on the CPU while locked).
- Bluetooth routes (HFP headsets, AirPods switching, CarPlay) and route-change restarts.
- Barge-in timing: duck/confirmation latency and cough/echo rejection with real VAD output.
- Microphone permission prompt and denial, media services reset, the stall watch.
- Audio stream latency over Tailscale.
- The played-back callbacks' timing on a phone: captions now come from them, not the 100 ms tick.
- The level meter's -50 to -10 dBFS range with voice processing on.
- VoiceOver speaking while the microphone is open (not echo-cancelled); the interruption line's wording for a call.
- The first-start question, the download progress and Cancel against the real FluidAudio download.

## Contract questions

1. The fixture has no frame of an unknown type, though the contract says parsers skip one. The parser test
   splices types 0, 3, 9 and 255 into it at frame boundaries.
2. "Byte-identical bodies": JSONSerialization writes a dictionary in its per-instance hash order, so text
   sends were never byte-stable (9 key orders in 50 builds of one body). Tests compare sorted-key JSON.
3. "A stop phrase alone ends speech": read as stop the reply and keep listening. Goodbyes ("bye", "that's
   all", "stop listening", "end the conversation") end voice mode. "Never mind" is in both desktop lists:
   while a turn runs it stops the task, otherwise only the speech.
4. Status questions ("how's it going?") are not in the contract; they go as spoken steers.
5. "Say that again" re-speaks through `say` with kind `notice`, the closer of the two kinds allowed.
6. The echo guard's 10-character floor applies to every match (the desktop applies it to fragments only).
7. A spoken steer that reaches the bridge after its turn ended was demoted by ChatModel's queue to a text
   message, so its reply was not spoken. Settled in v1.1 and done in part 2: the outbox row keeps the steer's voice
   session and the demoted message goes out with `voice: {session}` (`Tests/VoiceSteerTests.swift`).
8. VAD frames are 256 ms, so barge-in confirms after two more voiced frames. The silence indicator starts
   once VAD reports a pause; endpoints are checked on VAD events and a 100 ms session tick. The app's own
   pace settings are not measurements of Claude's pause lengths. Tune timing on a phone.
9. Done in part 2: THIRD_PARTY_NOTICES.md lists FluidAudio (Apache 2.0), Zone (MIT) and the models. Parakeet
   Realtime EOU 120M is under the NVIDIA Open Model License, not CC BY 4.0 (its model card, 2026-12-19), so its
   attribution is NVIDIA's notice; Silero VAD is MIT. No CC BY 4.0 model is used.
10. `-HMDemoVoice` also opened the old voice-memo recorder in demo mode, which would cover every voice UI test. The
    recorder hook is `-HMDemoRecorder` now.
11. A Release build carried the `HMDemoVoice` flag names (VoiceDemoBridge read them outside `#if DEBUG`). They are
    behind `DEBUG || HM_VOICE_DEMO` now; Tests/run-swift.sh passes `-D HM_VOICE_DEMO`.

## What was run (part 2, 2026-12-19)

Xcode's first-launch step was pending (CoreSimulator out of date), so no simulator ran. Run: Debug and Release
generic-simulator builds, `Tests/run-swift.sh` (all suites), VoiceMode, VoiceSteer and VoiceDemo 21 times each,
`xcodebuild build-for-testing` of the UI tests, and the 60 snapshots. Written, not run: `Tests/UI/Tests/
HMUIVoiceTests.swift` (five tests). Not rendered: accessibility-size snapshots.

## Simulator follow-up (2026-12-19)

- Xcode 27.3, Prometheus QA, iOS 27.2. Two consecutive `Tests/UI/run-ui.sh <udid>` runs each reported
  33 tests: 28 passed, 5 scroll-gate scenarios skipped as usual, 0 failed. The keyboard-resize scroll test
  passed both times, before the voice tests. No changes to those tests or to scroll code.
- Each of the five voice UI tests passed five consecutive isolated runs (`-only-testing`). Status assertions
  match the label and value in one accessibility snapshot when the interrupted caption gives way to a brief
  partial. The service-down case sends once before relaunch and once after the failure, so it also catches
  a stale sample transcript. The old build crashed on the second send with duplicate row ID `9000`.
- Debug and Release generic-simulator builds and `Tests/run-swift.sh <udid>` each exited 0. The Swift run included
  both simulator suites. `strings` found no `HMDemoVoice` flags in the Release executable.
- Re-rendered all 60 Catalyst snapshots at 375 and 440 pt in both appearances. Dimensions matched the previous
  renders for every state; the long 375 pt caption fits across three lines. No accessibility-size snapshots
  or on-device audio behavior were verified in this run.
