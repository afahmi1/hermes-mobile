# Voice mode: the app's voice core

The app half of [CONTRACT.md](CONTRACT.md), part 1: everything below the screens. No view uses it yet.
Code is in `App/Sources/Voice/` (host-testable) and `App/Sources/Voice/Device/` (needs a phone).

## Types and how they fit

```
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

- Listening: the engine's tap sends 16 kHz mono samples to the recognizer. It reports `speechStarted`,
  one `activity` frame per 256 ms of VAD, and `partial` text. `VoiceEndpointTracker` ends the utterance
  (600 ms after words that read complete, 1400 ms after trailing words, 30 s at most). The session calls
  `finishUtterance()` and gets `.final(text)`.
- Final text: `textPass` (personal vocabulary), then `VoiceEchoGuard` against `VoiceSpokenMemory` (what
  played up to 3 s before he started), then `VoiceIntent.classify`: stop speech, end voice mode, stop the
  task, spoken steer, or new voice turn.
- Speaking: `VoiceFrameParser` reads the audio stream; `sentence_start` marks an utterance in the player and
  PCM is queued. `VoicePlaybackLedger` names the utterance playing and the ms played; a 100 ms tick turns
  that into captions and notices when playback drains. A player that conforms to `VoicePlaybackReporting`
  (the demo's) instead reports each piece start and drain in order via `onPlayback`, so no caption is skipped
  by a late tick; the device engine is still read on the tick.
- `VoiceSession.onTransition` is called with every state change, in order; tests use it instead of polling.
- Barge-in: `VoiceBargeGate` mutes on the first voiced frame during playback, then confirms after 300 ms
  more voiced audio within 1.5 s: drop the queue, call `barge` once, ignore audio until `flushed`.
- Interruptions: `VoiceAudioEvent`s go through Zone's `InterruptionPolicy`: pause, then resume on iOS's hint
  or when the app comes back (`appBecameActive()`); 30 minutes held ends voice mode.
- The speech service going away (503 on create, `end` on the stream, 404) ends voice mode with a notice.
  It never touches the chat: a running turn carries on as text.
- Feedback: `feedback(.misheard)` and `repeatLast()` (`repeat`, then the reply again through `say`).
- Entry: `VoiceSession.make(chat:)` (VoiceSessionFactory.swift). Show it only when `BridgeCapabilities.voice`.

Wire changes outside `Voice/`: `startRun(voiceSession:)` and `followUp(…spoken:)` in API.swift add their
key only when set; `PendingSend.voiceSession` and `Outgoing.spoken` persist them; `ChatModel.send(…voiceSession:)`
and `enqueue(…spoken:)` pass them on; `BridgeCapabilities.voice` reads `voice_v1`.

## Simulator demo

Debug builds launched with `-HMDemo 1 -HMDemoVoice 1`: the demo bridge lists `voice_v1`, answers every voice
route and serves the shared fixture (rebuilt in code, checked byte-identical to `stream.bin`): turn_a's reply
after the first voice turn, turn_b's cut-off reply after the second. `VoiceSession.make` then uses
`ScriptedVoiceRecognizer` driven by `VoiceDemoScript` (two lines, said after 1.5 s and 2 s of listening) and
`DemoVoiceAudio`, which plays silently, paced by the PCM (24 kHz s16le; `playbackSpeed` speeds it up for tests). `-HMDemoVoiceDown 1` makes create answer 503.
`Tests/VoiceDemoTests.swift` runs this path on the host.

## What came from Zone

`App/Packages/ZoneCoreVoice` vendors PersonalVocabulary, PersonalWordMatcher, TextStyle (with
SpokenFormatting and TextJoiner) and InterruptionPolicy, without word lists; see its `VENDORED.md`.
Adapted, not copied: `VoiceAudioEngine` (Zone's `AudioCaptureEngine`: tap, 16 kHz conversion, 0 Hz retry
on route change, stall watch) and `VoiceModelStore` (Zone's `ModelProvisioner`: Application Support,
excluded from backup, free-space check). FluidAudio 0.17.7 is the version Zone pins.

## Not tested on a device

- Echo cancellation quality of voice processing on the shared engine (speaker, earpiece, Bluetooth).
- End-of-speech accuracy: VAD threshold 0.5, 256 ms frames, the 600/1400 ms holds in real rooms.
- Recognition accuracy (Parakeet EOU 120M), and the vocabulary pass with UITextChecker as the dictionary.
- Model download size and time (500 MB assumed for the space check), resume, first compile and load time.
- CPU-only inference speed, battery and heat.
- Memory with both models loaded.
- Background and lock-screen behavior (`audio` mode, models on the CPU while locked).
- Bluetooth routes (HFP headsets, AirPods switching, CarPlay) and route-change restarts.
- Barge-in timing: mute latency and cough rejection with real VAD output.
- Microphone permission prompt and denial, media services reset, the stall watch.
- Audio stream latency over Tailscale.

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
7. A spoken steer that reaches the bridge after its turn ended is demoted by ChatModel's queue to a text
   message, so its reply is not spoken. Sending it as a voice turn instead is a follow-up.
8. VAD frames are 256 ms, so barge-in confirms after two more voiced frames, and holds end on frame
   boundaries (600 ms becomes 768 ms). Tune both on a phone.
9. THIRD_PARTY_NOTICES.md does not list FluidAudio (Apache 2.0) or Zone (MIT) yet; it sits outside the app
   half's files.
