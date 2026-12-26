# Voice mode: the app half

The app half of [CONTRACT.md](CONTRACT.md): the voice core (part 1) and the screens (part 2, "Screens" below).
Code is in `App/Sources/Voice/` (host-testable), `App/Sources/Voice/Device/` (needs a phone) and the views in
`App/Sources/Views/Voice*.swift`.

## Types and how they fit

```
VoiceCenter   (@MainActor @Observable, owned by AppModel: one chat and origin, gateway capabilities, scene phase)
  └─ VoiceMode (@MainActor @Observable: download question, notice, feedback target)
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
  `speechStarted`, one `activity` frame per 256 ms of VAD, `partial` text and the model's `endOfUtterance`.
  `VoiceEndpointTracker` counts from the last voiced frame. The complete/trailing silence holds are Quick
  600/1400 ms, Natural 1100/2200 ms (default), and Patient 1800/3500 ms. Resuming speech restarts the hold; a
  turn ends at 30 s at most. The model's end-of-utterance can end a turn before the hold ("End of utterance"
  below). Send now skips the hold. The session calls `finishUtterance()` and gets `.final(text)`; empty text
  doesn't send.
- Hold to talk: the shared engine still handles duplex audio, but the recognizer gets mic samples only
  during a press. Release closes that input before requesting a final, with no endpoint timer or acoustic
  talk-over gate. A short press with no words sends nothing. Pressing during playback cuts the audio
  first. A cancelled press or leaving the app discards a still-held take.
- Final text: `textPass` (personal vocabulary), then `VoiceEchoGuard` against `VoiceSpokenMemory` (what
  played up to 3 s before he started), then `VoiceIntent.classify`: stop speech, end voice mode, stop the
  task, spoken steer, or new voice turn.
- Speaking: `VoiceFrameParser` reads the audio stream; `sentence_start` marks an utterance in the player and
  PCM is queued. The device player waits for 250 ms or the utterance boundary. `sentence_start` and `turn_end`
  close the preceding piece; standalone `say` has no end marker and releases a short prefill after 250 ms
  without PCM. After a mid-utterance underrun, playback resumes as soon as PCM arrives, not after a second
  prefill. The device retains decoded chunks until played, and checkpoints partial progress in the player's
  sample clock so a stopped engine can resume at the unplayed sample. Both players conform to
  `VoicePlaybackReporting`: captions follow piece starts and drains, not a polling tick.
- `VoiceSession.onTransition` is called with every state change, in order; tests use it instead of polling.
- Barge-in: tentative sound never changes gain. A cut requires another 300 ms of voiced audio within 1.5 s and
  recognizable words unlike the reply, or an explicit stop phrase or touch. On confirmation, drop unplayed
  audio, call `barge` once and ignore audio until `flushed`. Stop speaking does not cancel the text turn.
  With Echo cancellation off, ignore microphone samples and recognizer events while the reply plays. Listening
  returns after a natural drain or a touch cut. Hold to talk still cuts the reply before opening the mic.
- Interruptions: `VoiceAudioEvent`s go through Zone's `InterruptionPolicy`: pause, then resume on iOS's hint
  or when the app comes back (`appBecameActive()`); 30 minutes held ends voice mode. Configuration changes
  restart only a stopped engine. Route changes, interruptions and media resets do not barge or drop pending PCM.
- The speech service going away (503 on create, `end` on the stream, 404) ends voice mode with a notice.
  It never touches the chat: a running turn carries on as text.
- Feedback: `feedback(.misheard)` and `repeatLast()` (`repeat`, then the reply again through `say`).
- Entry: `VoiceCenter.app()` and `VoiceSession.make(chat:)` (VoiceSessionFactory.swift), shown only when
  `BridgeCapabilities.voice`. The microphone is asked before the models load, so a no costs no download.
- The session also has `micMuted` (`setMicMuted`: no samples, no recognizer events, replies still play),
  `inputLevel` (RMS from -50 to -10 dBFS on 0...1, set on the tick; voice activity stands in when no samples come),
  `failure` (microphone, speech service, models, other) and the chosen voice and tone (Settings › Voice).

Wire changes outside `Voice/`: `startRun(voiceSession:voiceTiming:)` and `followUp(…spoken:)` in API.swift add
their keys only when set; `PendingSend.voiceSession`, `PendingSend.voiceTiming` and `Outgoing.spoken` persist them;
`ChatModel.send(…voiceSession:voiceTiming:)` and `enqueue(…spoken:)` pass them on; `BridgeCapabilities.voice`
reads `voice_v1`. From build 100 `BridgeCapabilities.voiceDrafts` reads `voice_draft_v1` (VoiceCenter hands it to
`VoiceMode.draftsListed`), and `VoiceSendTiming.draft` becomes `voice.draft` on the send ("Drafts" below).

## Wake detector

Finds Standby's wake phrase ([STANDBY.md](STANDBY.md), section 7). `WakePhrase.swift` holds the text rules, the
phrase check, the scoring and the enrollment rule, `WakeGate.swift` the voice gate and the look schedule,
`WakeDetecting.swift` the seam, the tuning and a scripted detector. All three are pure.
`Device/FluidWakeDetector.swift` runs the models. None of them touches the microphone or the audio session.

- **Use.** `FluidWakeDetector()`, `await prepare(_:tuning:)`, then one task that awaits each `feed` in stream
  order: 16 kHz mono, any chunk size, never from the real-time tap. `phraseEnd` is the index of the first sample
  after the phrase. `reset()` forgets the audio, the counters and the cooldown and starts the count at 0; the
  models stay loaded until the detector is let go. The caller keeps the audio for the run-up to the
  conversation.
- **Cost.** With the gate closed a `feed` runs the small voice model once per 256 ms, about 0.5 ms. A look runs
  the speech model inside `feed`, about 60 ms on the Mac and slower on a phone, so whatever fills the queue must
  not wait for it. A look comes at the first voice frame after 1.0, 1.5 ... 3.0 s of speech, then every
  `tailEvery`, and once more when the gate closes.
- **Models.** `isInstalled()` is true only for whole downloads. `downloadBytes` is the size for the question,
  and `downloadModels(progress:)` is the only call that uses the network: it resumes after a cancel and fetches
  broken files again. Without models `prepare` throws `Failure.modelsMissing`, `feed` and `spell` return nil and
  nothing is created.
- **First load.** Core ML compiles the speech model on the first load and keeps the result in the app's caches:
  2 s and 439 MB on the Mac. There it added a copy each time the files were replaced or their folder moved, and
  never removed an old one, not even with the models deleted. Whether an app or system update does the same on a
  phone is not known. With no room to keep a copy, the Mac compiled at every load, held about 1 GB instead of
  60 MB and scored slightly differently, so the download refuses to start without that room. Load in the
  foreground.
- **Errors.** `prepare` runs each model once and throws if one cannot run. `feed` cannot throw: an error there
  closes the gate and the detector goes on. It shows in `stats()` as `gateOpenSeconds` growing while `looks`
  stands still.
- **Enrollment.** Check the typed phrase with `phraseProblem(_:)`. Record five takes of the phrase alone, call
  `spell` on each and give the answer to `WakeEnrollment.outcome(phrase:known:heard:spoke:)`. Keep the spellings, not
  the recordings. "Wake phrase settings" below has the rule and who calls it.

`bash Tests/WakeProbe/run-app.sh` compiles these four files on the Mac and feeds them the W1 corpus in
microphone-sized chunks. It needs the spike's scratch folder and no phone, and it says nothing about a phone's
speed, heat or battery.

Measured that way on 2026-12-24 with the standard tuning: four enrolled voices woke it in 62 of 64 clean clips.
As typed, `say` voices in ten conditions woke it in 390 of 1,600 (the spike's stored output for the same looks:
377). No recording has a person saying a wake phrase. People reading in noise stood in, with the first words of
each sentence as the phrase, and woke it in 1,094 of 1,360 (1,089); 236 more openings are left out because the
app refuses them as too common. An hour of people reading gave no false wake with the four phrases as typed, at
0.98 looks per second and 9 to 11% of one core; without the tail 0.67 and 6 to 7%. Nor did 2.35 hours with all
54 enrolled spellings added. One chapter there says "Prometheus" four times without "hey" and came closest:
-0.66, against the threshold of -0.4. The found end of the phrase was 76 ms from the true one at the median and
149 ms at the 90th percentile; 4 of 91 came over 200 ms late, past the default lead. After 3.5 to 6.5 s of
talking, a phrase followed by a pause woke it in 71 of 160 streams, 34 without the look at the gate closing.

One clip is a coin near the threshold: the score moves when the audio ends a tenth of a second later. Compare
totals, not single clips.

## End of utterance

From build 99. Before it a hands-free turn ended only on the silence hold.

**What the recognizer exposes.** FluidAudio 0.17.7's `StreamingEouAsrManager` decodes the model's
end-of-utterance token and offers it three ways: `setEouCallback(_:)`, the `eouDetected` property, and the
`eouDebounceMs` init parameter (how long the token has to stand with no new words before the callback; default
1280 ms). The app used none of them. `FluidVoiceRecognizer` set only the partial callback, so nothing of the
model's signal reached `VoiceSession`. Now it sets the callback with `eouDebounceMs: 0` and emits
`VoiceRecognizerEvent.endOfUtterance`. The signal goes out in audio order with the VAD frames (`VoiceEouOrder`):
at once if the latest frame was silent, otherwise right after the next frame; a partial that arrives first takes
it back. It enters the session in `VoiceSession.handle(_:)`, `case .endOfUtterance`. The model and the 160 ms
chunks are unchanged. FluidAudio reports one end per `reset()`: after a pause he talks through, the rest of
that utterance gets no second signal and ends on the hold.

**The rule** (`VoiceEndpointTracker.silenceHold`). A hands-free turn ends at the earlier of:

1. the silence hold for his pace and words, or the 30 s cap (both unchanged), and
2. the model's end-of-utterance, which counts only while his words read complete (`VoiceEndpointing.shape`)
   and never before a floor of silence since the last voiced frame: Quick 500 ms, Natural 950 ms, Patient 1200 ms.

With a signal the deadline is `min(hold, max(signal, last voice + floor))`. Trailing words, a bare stop phrase
and a fixed hold keep the full hold whatever the model says. A voiced frame takes the signal back, and the full
hold runs from the new speech. Hold to talk has no timer and ignores the signal. Send now is unchanged. The bar
drains to the same deadline, so it shortens when the signal arrives. The rule is on for everyone and is not a
setting. A Debug build launched with `-HMVoiceEOU 0` turns it off (`VoiceSettings.endOfUtteranceAssist`). Off,
or with no signal, the turn ends on the hold exactly as before.

**What "read complete" means on the phone.** The recognizer's text is lower case with no punctuation, so
`shape` can call words complete only by their first word (33 openers: "what", "check", "can", "show", ...), and
never when the last word trails ("and", "in", "the", ...). A plain statement such as "i need to restart the
gateway" reads incomplete: it waits the trailing hold (2200 ms at Natural), as it did before, and the signal
does not shorten it (`Tests/VoiceLogicTests.swift`, `endOfUtteranceRule`).

**Measured on the Mac.** `Tests/VoiceEouProbe/run.sh [work dir] [debounce ms ...]` runs the same model (CPU,
160 ms chunks, 100 ms buffers) on speech made with `say`, and prints when the callback fires in audio time. It
needs no phone or simulator. Run of 2026-12-20; "after" is the signal's position less the end of the speech.
Positions move in steps of the 100 ms buffers and the speech end is found by level, so read each as within
about 100 ms.

| Speech (`say`) | Heard as | Debounce 0 (the app) | Debounce 1280 (default) |
| --- | --- | --- | --- |
| "what time is it in Tokyo" | what time is it in toti | 240 ms after | 1540 ms after |
| "check the logs" | check the logs | 270 ms after | 1570 ms after |
| "I need to restart the gateway" | i need to restart the gateway | 535 ms after | 1835 ms after |
| "check the logs and" | check the logs in | 415 ms after | 1615 ms after |
| "check the logs", 700 ms, "for today" | check the logs for today | 170 ms after the first part; none after the second | none in the pause; 2059 ms after the second part |
| "check the logs", 1500 ms, "for today" | check the logs for today | 170 ms after the first part; none after the second | 1470 ms after the first part |
| question, 2500 ms, command, no reset | (both, joined) | 240 ms after the question; none after the command | 1540 ms after the question |
| 6 s of silence; 6 s of noise | (nothing) | none | none |

What this shows: at the default debounce the signal comes later than the Natural hold, so it could never
shorten a Natural turn. At 0 it came 170 to 535 ms after the speech. The model signals on a trailing "and" and
before a pause he talks through, so it is not trusted alone: the words and the floor are the guard. It did not
signal on silence or on noise. Synthetic speech on a Mac CPU is not his voice in a room.

**Why Natural waits 950 ms.** A command and the first half of a longer command can sound identical. The
callback alone cannot tell them apart. We fed the same clips at wall-clock pace through FluidAudio, Silero VAD
and `VoiceSession` on the Mac, with a fake chat and no microphone or network. We varied the initial silence
(1000, 1080, 1160 ms) to move the words relative to the audio frames and kept feeding audio after a send.
With the old 350 ms floor, "check the logs" (700 ms pause) "for today" split on all three runs. The steer
lost "for" twice. The gap between voiced frames reached 825 ms, longer than the acoustic pause. At 950 ms
the next voiced frame cancelled the hint in all three runs, giving one "check the logs for today", no steer.
The 250 ms pause also stayed together. After a trailing word and a 1024 ms pause the recognizer still heard
"and" as "in", but kept "look for warnings" in the same turn, just as with assist off.

For completed speech, median last-voiced-frame to send start (assist off → on) was 1156 → 1015 ms for
"check the logs" and 1162 → 1009 ms for "what time is it in Tokyo". These are three paired observations per
clip, not iPhone or end-to-end times. A longer pause or late voice detection can still split a complete-sounding
phrase. Quick intentionally gives less time (its ordinary hold is only 600 ms); Patient gives more than
Natural's full hold. `eou_resumed` counts speech within 2 s of an early end without intervening playback.
It flags possible cutoffs, not proof that any lost words were recovered. The deterministic session test is
`Tests/VoiceSessionTests.swift`, `continuationAfterAnEndHint`.

**Diagnostics.** The voice row counts `eou_signals` (heard in a hands-free turn), `eou_sends` (turns the rule
ended before the hold), `eou_cancelled` (speech resumed before the floor after a signal) and `eou_resumed`. A voice
turn's send carries `speech_end_to_send_ms` (last voiced frame to the start of the send) and `hold_ms` (the
hold for his pace and words; left out in Hold to talk) in its `voice` object, each only as an integer from 0 to
59999, which is what the bridge's latency row keeps (docs/voice/bridge.md).

## Drafts

From build 100 (CONTRACT.md, v1.4 "Drafts"). The phone sends a draft of a hands-free turn at a pause so the Mac's fast
lane can start answering while the phone still waits out its hold; the two waits overlap. Only on a bridge that lists
`voice_draft_v1`. Without it no draft call goes out and every request is what build 99 sent
(`Tests/VoiceDraftsTests.swift`, `withoutTheCapabilityNothingChanges`; `Tests/VoiceDemoTests.swift`).

**The rule** (the drafts extension at the end of VoiceSession.swift). Hands-free only. Each voiced frame arms a timer
350 ms after it; a partial that arrives later in the pause checks again. One draft goes out when the words so far read
complete (`VoiceEndpointing.shape`), no turn runs or is starting in the chat (`VoiceChat.draftChat` is nil then, and
for a chat with no id on the Mac yet), no draft already holds these words, and the echo guard would not drop them. Its
text is the partial after the same vocabulary pass as the final. `POST /m/voice/sessions/<vs>/draft` with
`{"draft_id": "vd_<16 hex>", "profile", "session", "text"}` runs on its own task, outside the session's `inFlight`, so
nothing waits on it. A failure, 409 or 404 marks it refused, which counts as no draft and is not retried for the same
words.

**Cancel** (`DELETE .../draft/<id>`, fire and forget) on the next voiced frame, mute, the end of voice mode (any
failure that ends it included), an interruption, the microphone closing for playback (echo cancellation off), and a
final that is not a new turn: a stop phrase, a goodbye, a task stop, a steer, an echo or nothing. The draft's POST is
cancelled first and the DELETE goes once it has ended, so the DELETE never reaches the bridge before its POST. A refused
draft is not deleted. One draft is open at a time: new words in the same pause cancel the open one before the next POST.

**The send** is unchanged: the same holds, end-of-utterance rule and durable outbox. It names the open draft (`voice.draft`,
kept in `VoiceSendTiming.draft` so a staged retry carries it) whatever the final words are, unless its POST was refused.
The bridge compares the words with its own fold (NFKC, case, punctuation and whitespace ignored) and uses the draft only
when they match; otherwise its latency row says `mismatch` and the send runs as if there were no draft. The send ends
the draft on the bridge, so no DELETE goes for it. `VoiceDraft.fold` (lower case, every character that is not a letter or
digit becomes a space) only keeps a second draft of the same words out of one pause. Until the joined probe below, the
phone compared the words itself and cancelled the draft on a difference, so the bridge never saw `mismatch` and the two
folds disagreed ("a part" and "apart" are the same words to the bridge). Send now and Hold to talk make no drafts; a send
from Send now still names a draft already open. A hanging or failing POST never moves the send:
the tests pin the send to the same millisecond as without drafts (`aHangingOrFailingDraftNeverDelaysTheSend`).

**Not a setting.** On for everyone whose bridge lists the capability. A Debug build launched with `-HMVoiceDraft 0`
sends none (`VoiceSettings.sendsDrafts`).

**The turn stream.** `run.started` may now carry `lane` (`fast` or `agent`), and later bridges may add fields and
event names. The app ignores what it does not know; `Tests/VoiceTurnEventsTests.swift` reads such a stream through the
real `ChatModel` and checks each reply shows once with no error. The decoder needed no change.

**Diagnostics.** The voice row counts `drafts_sent` (POSTs), `drafts_cancelled` (DELETEs) and `drafts_attached`
(sends that named a draft), numbers only and always present, beside the `eou_` counters. The bridge stores them through
`_VOICE_OPTIONAL_COUNTS` in Bridge/bridge_diagnostics.py, so older builds' rows simply lack them.

**Limits.** The first turn of a chat that has no id on the Mac yet gets no draft. The 350 ms counts from the last voiced
VAD frame, as the holds do. The phone does not hear the bridge's verdict on a draft (used, mismatch, none); that is in
the bridge's latency row.

**Joined probe.** `Tests/VoiceDraftProbe.py` runs this Debug app in the QA simulator against this tree's bridge as its own
process (`Tests/voice_draft_bridge.py`: lane on, the real recording sink on a scratch Hermes home with its own state.db, a
scripted lean model, the bridge tests' fake gateway) and the real speech service, on scratch ports. Only recognition and
the lean model are scripted: the Debug, simulator-only `HMVoiceProbeSpeech` launch environment value (beside
`-HMVoiceProbeUtterance`) speaks a turn into the real session as 256 ms VAD frames, partials and one end-of-utterance;
session, `API` transport, `ChatModel` and audio engine are the real ones. It checks scenarios a to f (draft used, speech
resumed, changed words, a task handed off, a shadow bridge, Hold to talk) from both sides, and `--measure` times 20 runs
of (a). Evidence per run: the app's `HMVoiceProbe` lines, the bridge's request and event log, its latency row, the
stored rows and a screenshot. Run it like the playback probe (`--app`, `--udid`, `--bundle`, a dedicated bundle id).

## Screens

- Entry: the send slot shows the voice control (a waveform in the send glyph's circle) while the draft is empty and
  the bridge lists `voice_v1`, so it replaces a disabled Send or Queue. VoiceCenter refreshes its capabilities when
  the app becomes active, on gateway changes or reconnect, on opening a chat, and before a headless start.
- First start: an alert says what downloads and its size before anything does (about 230 MB: Parakeet EOU at 160 ms,
  compiled, about 225 MB, plus Silero VAD about 1 MB, summed from the Hugging Face file listings, not measured on a
  phone). The bar then shows the download's percent of that size with Cancel; Cancel leaves no failure behind.
- The voice bar takes the input row's place only: questions, the outbox and other trays above it stay, and the
  transcript stays scrollable and keeps updating. Two rows of fixed height so the transcript never jumps while he
  talks: the words (his partial words, the caption being spoken, or one line about the state) and the controls
  (status with the live level meter, primary control, mic switch in Hands-free, "type instead", End). The
  primary control sends the current words or stops spoken playback; in Hold to talk it opens the mic for the
  press. During a hands-free pause the status reads "Sending soon" and a thin bar drains towards the current
  endpoint: the hold, or the earlier end once the recognizer signals end-of-utterance. Speech clears the drain
  and the next pause starts fresh. At standard text sizes the caption has up to
  three lines without increasing the bar height. "Say that again" and "Sounded wrong" sit
  beside the words while a reply plays and until his next words go out. The keyboard goes down at start; the
  keyboard control ends voice mode and brings the message box back with the keyboard up.
- Failures end voice mode and leave one line above the message box: Settings for the microphone, Try again for the
  models, nothing for a missing speech service ("Typing works as usual."). A call pauses with the reason.
- Leaving the chat ends a session started on that screen. A session started by the center with origin `standby`
  stays up, and opening its chat shows the running bar. Starting a new session ends any prior one first. The
  headless entry only handles a ready target chat; arming and the wake are "Standby" below.
- Settings › Voice: Talk mode and Wait before replying (Hands-free only) are read at session start, as are voice
  (female, male) and tone (sent only once chosen). Personal words go over Zone's
  vocabulary file; the speech model's size with Delete; the models' attribution. By default, Bluetooth uses
  A2DP output and the built-in mic. **Use headset microphone** also permits HFP call audio. **Echo cancellation**
  is on by default. Both settings apply to the next voice session or local audio test.
- Accessibility: one status element (state as label, the words as value, updates frequently); every control has a
  label, value or hint; an announcement when voice mode ends, none while the microphone is open (VoiceOver's own
  speech is not echo-cancelled and could be heard as his words). The words row grows to five lines at the
  accessibility sizes and the controls stack. Reduce Motion stills the meter and shows only the static "Sending soon"
  status, with no drain. VoiceOver never sees the drain's ticks; in Hold to talk, double-tap "Start talking" and then "Send".
- Snapshots: `Tests/UI/voice-snapshots.sh [dir]` renders every bar state and the failure lines, light and dark, at
  375 and 440 pt, on Mac Catalyst (no simulator). Catalyst ignores Dynamic Type, so it renders no AX sizes.

## Conversation from Standby

What the phone does after it hears the wake phrase (docs/voice/STANDBY.md, section 8). No screen is involved.
`VoiceCenter.runStandbyConversation(_:)` takes the audio, runs one hands-free session with origin `standby` and returns
when it is over. It uses the same `VoiceMode` and `VoiceSession` as a session started from a chat, so opening that chat
shows the voice bar. In every other session `VoiceSession.conversation` is nil, and nothing below applies.

**Audio.** The microphone belongs to Standby. Its samples come as an `AsyncStream<[Float]>` (16 kHz mono) that starts
200 ms before the phrase ended. `VoiceHandedAudio` reads it with one task: every block once, in order. Reading starts
when the recognizer runs, so what he says while the models load waits in the stream. `VoiceAudioEngine` with
`capturesMicrophone` off only plays: no tap, no audio-session call, no watch for a stalled input, and it never touches
its input node (`VoiceAudioSessionPlan.handedIn`). There is no echo cancellation, so blocks that arrive while a reply
plays are thrown away. They are not kept for later.

**Catching up.** The recognizer works through waiting audio faster than he said it. Until it has caught up, the end of
his sentence is judged on the time the audio was recorded, not on the time it was read. A request said in one breath
with the phrase then goes out as soon as the session is ready. It goes out when the recognizer has heard its end
(`finishHeard()`), with nothing in it of what still waits, and that is heard next as if it were said now. Until the
recognizer has caught up, nothing counts as silence. Waiting audio is passed on in pieces of 160 ms, so words and voice
frames come in the order he said them.

That lasts until the first reply. When a reply starts to play, the recognizer drops what still waits, unheard
(`forgetWaiting()`). What the microphone records during the reply is not kept either. After it he is heard live, and the 8 s
of silence count from there. Without this, talk from before the reply became a new message after it, or kept the
conversation open: with 44 s waiting it ended 31 s after the reply.

**Talk during a long turn.** While a turn runs, what he says steers it. 8 s after his last words to it
(`VoiceConversationLimits.steerMs`) the microphone is ignored until the reply has been said, so talk around a pocketed
phone becomes nobody's message. Each steer gives him 8 s more, a noise does not, and he is never cut off in the middle of a
sentence. The reply's end opens the microphone again, and so does the bar's stop button. Voice mode started from a screen
does not do this.

**The phrase is not part of the message** (`VoiceWakeTail`). Two rules, for the first thing he says only:
- Voice in the first two voice-activity frames (512 ms) is the end of the phrase, not speech. If he then pauses, the
  words heard before the pause are the phrase's, whatever they are. A word counts once a second quiet frame followed it.
- If he talks straight on, the phrase or the end of it goes by its spelling: the typed phrase and the taught spellings,
  the same consonants with other vowels ("apromethus"), or at least four letters of the last word's end ("theus").

Not covered: a phrase end that was put about half a second too early, and no pause. Then a stray word can stay at the
start of the message ("easy as what time is it").

**The sound.** `VoiceEarcon` makes two soft notes (240 ms, peak 0.12) in code. They start at the wake: before the Mac is
asked for anything and before the models load, so he knows at once that the phone heard him. `VoiceSound` plays them on a
`VoiceAudioEngine` of its own (`VoiceConversationSetup.player`), which makes no session call and is gone when they are over.
The session's own player is for the replies. Each conversation has one such sound. There is none when the setting is off, or
when this phone knows by itself that nothing can start: signed out, no models, or Standby no longer holds the audio session.
The recognizer gets nothing until the sound is over, and then everything, also what he said over it. Debug builds on the
simulator log how long after the wake the player had it (`HMStandby {"e":"sound","ms":…}`).

**A Mac that does not answer.** From the wake, everything the Mac has to do before the session can listen gets 8 s, all of
it together (`VoiceConversationLimits.macMs`, counted by `VoiceMacTime`): its features, the bots, the chat, the voice
session. A request that is still out then is cancelled and the conversation ends as `not_ready`. Without the limit one
silent request took 41 s: the app gives a GET 20 s and then tries it once more. The time the speech models take to load is
the phone's own and is not counted. A wake asks for the features with a request of its own. It does not join one that a
screen started, because that one can hang since the Mac went away.

The next wake must not meet the same dead connection. Tailscale serves the bridge over HTTP/2, and URLSession keeps such a
connection when it goes silent: every later request goes into it and waits too, also after `flush()`, until TCP gives it up.
So when the 8 s are over, `API.leaveConnections()` sends new requests to new sessions. What still runs on the old ones goes on.

**A question on its way.** The Mac has a message once it has answered `POST …/send-once` with the id of the turn it started.
It gets 8 s for that from the moment the words are handed to the chat (`VoiceConversationLimits.takeMs`), a new chat made for
them included. How long the turn then runs does not count. When the time is up, the request is cancelled, the app leaves the
connection as above, and the conversation ends as `error` (the Mac's rows have no better word). Without the limit the question
hung until the request gave up after 60 s, without a sound, while the phone was listening again.

- His question does not go out later by itself. A send that was not confirmed is otherwise sent again when its chat is
  opened. Here `ChatModel.sendVoiceTurn` takes it back, and his words are in the message box of that chat, beside what he had
  typed there. If only the Mac's answer was lost, the turn runs all the same, and the chat shows it.
- One message goes after the other (`VoiceConversation.handOver`). What he says while the question is on its way waits, goes out
  once the Mac has the question, and is forgotten when it never does.
- When he ends the conversation himself in these 8 s, or a call does, the question stays on its way, as one from a chat does.
- The voice session on the Mac is not closed from here: nobody would answer. The bridge drops one without a listener after 120 s.

**A Mac that goes silent in a reply.** Its stream of sound carries a keepalive at least every 10 s. After 45 s without
anything the request for it gives up, and a conversation is over then: as `error`, with the falling notes, on a connection
the next wake does not get. Four more tries only made him wait longer, 83 s in all in the simulator. What the reply had said
by then stays in the chat, and the turn on the Mac is left alone. A stream that fails at once is tried again four times in
7.5 s, and then it ends the same way. Voice mode started from a screen makes those four tries in both cases, as before. When
the chat already had the whole text of the reply and only its sound is missing, the conversation ends sooner: 15 s for the
sound and 8 s of silence, as `silence`, without the falling notes.

When a conversation ends as `not_ready`, or because the Mac did not take a question or fell silent, he hears the same two
notes falling (`VoiceEarcon.cannotPCM`, 300 ms), so he knows that the phone heard him and could not go on. A player of the
same kind plays them, with no session call, after the first sound if that still plays, and Standby listens again when they
are over. There is no sound when the setting for the first one is off, when Standby no longer holds the audio session, or
when he started voice himself, changed the Mac or turned Standby off in the meantime. `seconds` in the result is all of it,
from the wake to the end, for every way a conversation can end.

**How it ends.** Times are in `VoiceConversationLimits`, on the session's clock. The end waits for the voice-activity
frame that was being recorded, so speech that began in time is not cut off.

| `why` | when |
|---|---|
| `no_speech` | 6 s of listening and nothing said, also in a chat where a turn from before still runs. Noise without words does not start the count again. |
| `silence` | 8 s after a reply has finished. Also after the closing line below, or 5 minutes of a running turn in which nobody said anything. The turn goes on. |
| `goodbye` | a goodbye phrase. When nothing plays and no turn runs, any stop phrase ("never mind", "stop"). |
| `error` | the voice session, the recognizer, the player or a send failed: the Mac answered with an error, or something broke later. Also a question that the Mac did not take in its 8 s, and a Mac that fell silent in a reply: then he hears the two falling notes. |
| `no_audio` | the Mac ended the reply's speech (`turn_end`), no sound of it came, and the chat has its words. He hears the two falling notes at once. |
| `user` | End in the chat, or voice mode started in another chat. |
| `interrupted` | a call, Siri or an alarm; the handed-in audio ended; the gateway changed; the waiting task was cancelled. |
| `not_ready` | nothing started: signed out, no bots, no `voice_v1`, no AI consent for that chat's provider, no models, or a Mac that cannot be reached or needs more than its 8 s. He hears two falling notes. |

A reply has finished when no turn runs, the Mac sent `turn_end` and the player is empty. If `turn_end` never comes, 15 s
after the turn ended counts as finished.

**No silent reply.** The Mac sends `turn_end` for a reply it could not say too, with no audio before it. Then `no_audio` ends
the conversation, in the same moment if the chat already has words of the reply, else when the first ones come. The turn
goes on in the chat.
- A reply that is only late is still spoken: no `turn_end` has come, and the Mac may take 10 s for the first sound.
- A line about a tool that takes long is not the reply. Any other frame of sound is.
- Not for a turn that was running before he spoke, for one he cut short, or for a reply without words. He is not cut off while
  he talks: what he says goes out first.
- A reply that breaks off in the middle cannot be told from one that is over.

**A turn that needs him.** When the chat has an open approval or question, the Mac's own spoken prompt is cut, the
session says "That needs your OK in the app." through `say`, takes nothing he says for the answer, and ends. The
notification that opens the chat is the chat's own (`ChatModel.notify`), so there is one, from the phone or from the Mac.

**The chat** (`VoiceConversationChats`, setting `hm.standby.chat`). `new`: a new chat on the bot `default`, or on the
first bot. The same chat goes on for 15 minutes after its last turn. `<bot>/<session>`: always that chat. If the one
unsent new chat has words in its message box, the conversation gets a chat of its own. A message he says never clears
what he typed.

**"Talk to Hermes"** (`TalkToHermesIntent`) opens the same chat and starts voice mode there as a tap would. iOS lists App
Shortcuts from the installed app, so it cannot be hidden on a bridge without `voice_v1`. There it only opens the chat.

**Debug.** `-HMStandbyConversation 1`, with `HMStandbyConversationWav=<16 kHz mono WAV>` in the launch environment, runs
one conversation at launch with that file as the microphone and prints `HMStandby conversation {json}`. It needs the
voice models in the app's container and a scripted bridge (`Tests/standby_bridge.py`). Simulator Debug builds only.

Tests: `VoiceHandedAudio`, `VoiceConversation`, `VoiceConversationChat`. Not tested on a phone: playing in the background
on Standby's session, and how loud the sound is.

## Simulator demo

Debug builds launched with `-HMDemo 1 -HMDemoVoice 1`: the demo bridge lists `voice_v1`, answers every voice
route and serves the shared fixture (rebuilt in code, checked byte-identical to `stream.bin`): turn_a's reply
after the first voice turn, turn_b's cut-off reply after the second. `VoiceSession.make` then uses
`ScriptedVoiceRecognizer` driven by `VoiceDemoScript` (two lines, said after 1.5 s and 2 s of listening) and
`DemoVoiceAudio`, which plays silently, paced by the PCM (24 kHz s16le; `playbackSpeed` speeds it up for tests). `-HMDemoVoiceDown 1` makes create answer 503.
The UI tests add `-HMDemoVoiceSlow N` (play N times slower so a caption stays up), `-HMDemoVoiceBarge 1` (the second
line talks over the reply, paced to its slowdown) and `-HMDemoVoiceFirstRun 1` (models count as missing, so the download question
shows). `-HMDemoVoiceScenario pause|send-now|eou|stop-speaking` runs the voice handoff fixtures. The scripted
recognizer signals end-of-utterance after the first silent frame that follows speech, once per utterance, as
FluidAudio does. `eou` pauses for 1280 ms after words that read complete ("Check the logs today"), under the
Patient hold of 1800 ms: with the rule the first part goes out in the pause, and with `-HMVoiceEOU 0` the line is
one message. `pause` trails off ("Check the logs and"), so its signal ends nothing. Selecting Hold to talk
in Settings makes the demo say one line only while the control is pressed. These voice flags exist only in Debug
builds and the host tests (`-D HM_VOICE_DEMO`); a Release build carries none.
The old voice-recorder screenshot hook, which also used `-HMDemoVoice`, is now `-HMDemoRecorder 1`.
`Tests/VoiceDemoTests.swift` runs this path on the host.

Sample Mode's server starts over on each app launch and reuses row IDs. The app uses that server for its sample
transcript instead of reading or writing a disk snapshot that could mix rows from different launches. Real gateway
transcripts keep the disk cache.

## Real playback check and diagnostics

- **Play test sound** and **Play test voice** work without a bridge or speech models. They ask for mic permission
  to open the same duplex audio session without feeding mic samples. Both send 24 kHz s16le to the reply decoder
  and player: either a one-second 440 Hz tone or a bundled 3.2-second Caramel-2 reply (153,600 bytes). Compare the
  same sample with Echo cancellation on and off; the result shows the output route, volume and setting.
- To verify the real reply path on Prometheus QA, use a scratch bridge with a fake gateway and real
  PrometheusVoice on OS-assigned loopback ports. With `TMPDIR=$HOME/.hermes/cache/scratch/voice-app-tmp`, an idle
  QA simulator and an installed-model-independent Debug app built with a dedicated `HERMES_BUNDLE_ID`, run the
  following from the worktree. The harness installs the scratch app and grants it simulator mic access.

  ```sh
  export TMPDIR="$HOME/.hermes/cache/scratch/voice-app-tmp"
  mkdir -p "$TMPDIR"
  source Bridge/hermes-python.sh; hermes_python
  "$PY" Tests/VoicePlaybackProbe.py "$TMPDIR/fresh-probe" --app "$APP" --udid "$UDID" --bundle "$BUNDLE"
  ~/PrometheusVoice/.venv/bin/python Tests/VoicePlaybackMetrics.py "$TMPDIR/fresh-probe"/{clean,echo,configuration,bursty} \
    --compare-echo "$TMPDIR/fresh-probe"/{clean,echo}
  ```

  `--case` selects individual runs. `--echo-off` and `--headset-mic` exercise the audio session options without
  changing stored defaults. The harness launches with scratch `HMServer`/`HMToken`, `-HMVoiceProbeUtterance`,
  `-HMVoiceProbeMixer 1` and `-HMVoiceProbeScenario`, never with `-HMDemo`. Only recognition is replaced. It records
  the actual delivered PCM (`wire.wav` and frame timestamps) and the main-mixer tap (`mixer.wav`). The config
  probe pauses the engine and posts one notification while audio is playing; the burst probe targets one 400 ms
  delivery gap after 320 ms of PCM. Echo simulates sustained voiced VAD, not acoustic feedback. The waveform
  comparison ignores ordinary source pauses and leading/trailing capture padding. The tap is upstream of the
  physical route; while the engine is stopped, the WAV clock doesn't measure the wall-clock pause.
- `--case borrowed` holds the microphone with Standby's own engine, `-HMStandbyProbeHold 1` (Debug simulator only). The probe checks
  that every wire frame played back, the live `playAndRecord` recipe still matches after the borrower stops, and
  the base engine's input tap keeps getting buffers. It does not establish physical audibility or Bluetooth routing.
- Build 96 playback comparison on iOS 27.2 QA (3.2 s, missing / extra mixer time / gain steps): clean
  `0 / 0 / 0` before and after; simulated echo `0 / 0 / 3` to `0 / 0 / 0`; stopped-engine notification
  `837 ms / 0 / 0` to `0 / 20 ms / 0`; burst `0 / 96 ms / 0` to `0 / 85 ms / 0`. After the fixes, clean and
  echo match sample for sample after removing idle padding. The burst's measured wire gap was 410 ms with
  320 ms of audio buffered; the 85 ms mixer gap is within one render quantum of that 90 ms shortage. Diagnostics
  counted one underrun in that case and one mid-reply restart with 1,813 ms rescheduled in the configuration case.
  These injections reproduce software failure modes, not causes proven on the iPhone.
- The session uses `.default` with A2DP unless the headset microphone and echo cancellation are both on:
  [`voiceChat` implicitly adds HFP](https://developer.apple.com/documentation/avfaudio/avaudiosession/mode-swift.struct/voicechat).
  With echo cancellation on and headset input off, the app enables voice processing, then reasserts the
  A2DP-only session policy if the voice unit changed the mode. The simulator can report that policy but cannot
  establish a Bluetooth route. A leftover system permission alert can block a later probe at `scenePhase != .active`;
  dismiss it or reboot the existing QA simulator, not a new one.
- If Standby already holds the session, voice mode, test sounds and voice memos leave its settings and activation
  alone. The voice graph uses raw I/O on that hold: even enabling voice processing can change the underlying mode.
  Hands-free recognition uses the existing no-echo-cancellation behavior (mic input is ignored during replies).
- On iOS 27.2 QA, the original graph got an I/O configuration change just after voice processing started.
  The stream returned 200 and all nine PCM buffers decoded and scheduled at full gain, but none had a
  played-back callback. Reconnecting player → mixer → output after configuration changes yielded nine callbacks
  for the same reply. The simulator reports Speaker/MicrophoneBuiltIn, not a physical earpiece or real acoustic
  echo. It proves graph playback, not what was audible on the iPhone or what caused build 94 to be silent there.
- **Share voice diagnostics with your Mac** is on by default. An explicit off setting stays off. The app
  posts only to its signed-in bridge, `POST /m/diagnostics/voice`, on background and on session end. A final
  report replaces the earlier checkpoint with the same random report ID. The bridge stores one JSON line per
  session in its `diagnostics/voice.jsonl` (0600, bounded retention). The upload is best effort. A Mac with an
  older bridge may not accept it. Read it with `python3 Bridge/bridge_diagnostics.py --kind voice` or add
  `--path <scratch-state>/diagnostics/voice.jsonl` for a scratch run.
- The row has frame counts, received/scheduled/played PCM ms, system output volume, routes and fixed error
  categories. `underruns` counts a drained queue followed by more PCM for the same utterance, `rescheduled_ms`
  counts retained audio put back on the player, and `restarts_mid_reply` counts recovered playback graphs.
  `played_ms` includes confirmed buffers and the rendered checkpoint at a restart. Neither proves audibility.
  `echo_cancellation` is the session setting, `bluetooth_output` is the most recent route (`a2dp`, `hfp`, `none`),
  and `headset_microphone_used` describes the actual input port, not permission to use it. New rows have no duck
  counters; older rows remain readable. From build 99 the row also has the four `eou_` counters ("End of
  utterance" above); the bridge keeps them from the commit that added them to `_VOICE_OPTIONAL_COUNTS`, and an
  older bridge accepts the row and drops them. No transcripts, audio, device/port names or chat IDs are sent.

## Standby (the wake phrase)

The app half of [STANDBY.md](STANDBY.md), phase B1: it holds the microphone from the background, runs the detector and
says when the phrase was said. What follows is "Conversation from Standby" above. Nothing of it runs unless
`hm.standby.enabled` is on and the bridge lists `standby_v1`.

```
StandbyCenter     (@MainActor @Observable, `AppModel.standby`): state, the reason it is off, on/off, app phase, sign-out
  ├─ StandbyMachine     pure (state, event) -> (state, [effect]): section 6, P1 to P4, P8
  ├─ StandbyAudio       StandbyEngine (device) · a fake microphone (tests)
  │    └─ StandbyDriver every session and engine call, on one queue; P1 and P2 are checked right before the call
  ├─ StandbyRing        the last 8 s in memory, numbered from the arming; `stream(from:)` replays, then goes on live
  ├─ StandbyListener    one task that feeds the detector (`WakeDetecting`) and turns its positions into the ring's
  ├─ StandbyIsland      what the Dynamic Island and the Lock Screen say (../system-surfaces.md); the center only tells it
  └─ StandbyReporter    rows of section 10: at most 200 waiting, three tries, then dropped
```

- **What iOS says**: each notification about an interruption comes to the center as a `StandbyNotice`, with everything in it.
  iOS 27 says it twice, in its old way (`began`, `ended`) and in a new one (`inactive`, `recommendation`), in either order. The
  first of the two counts, and one that comes within a second as its twin is only written down with it. A session that ended
  because the app gave it back (`src` is not `system`) is written down and changes nothing.
- **Rows of version 2** go only to a bridge that lists `standby_diagnostics_v2` (bridge.md, "Version 2"): `intr` for what iOS
  said, `try` for each call of a try, and the number of the interruption on `pause` and `resume`. The state of the app, other
  audio and the background time left are read when iOS speaks and when a try begins, so all calls of one try have the same.
  `StandbyReporter` looks at the version when it makes a report. A bridge without version 2 gets what it always got: one row
  it does not know would cost the whole report. A refused try of the 60 s kind writes no row in either version.

- **Arming** happens with the app active and everything in `StandbyChecks` settled, else `need` names the first thing
  missing. The order is base hold, session (`StandbySessionPlan`), input-only engine, first buffer, detector. Opening the
  app while armed touches neither the session nor the engine; it only fetches the tuning and checks again.
- **Fewer interruptions**: while armed, the session asks not to be interrupted by system alerts
  (`setPrefersNoInterruptionsFromSystemAlerts`), and takes that back when Standby lets go. By Apple's header a call that rings
  as a banner then takes the microphone only when he accepts it. One that fills the screen still takes it. A phone that
  refuses the wish writes an error row and Standby arms all the same.
- **The engine** has an input tap and nothing else. `AudioEngineGuard` (an Objective-C target in
  `App/Packages/ZoneCoreVoice`) starts it, because AVAudioEngine raises exceptions Swift cannot catch.
- **Coming back**: an interruption stops the engine and makes the session inactive. When it ends, or the call does, one try
  is `setActive(true)`, the one activation allowed in the background, and then one new engine. No engine starts before the
  activation is good, and `setCategory` is never called. `StandbyResumePlan` is that order as a pure value; the driver makes
  the calls it names. The next tries come 0.3, 1, 3, 10 and 30 s after the first.
  - iOS refuses the activation: the ladder goes on with activations only. After the last one it is `paused(needsForeground)`
    with one notice. If the last answer was '!pri', something still has the microphone: Standby stays `paused(interrupted)`,
    he is told once, and it tries again every 60 s and whenever iOS recommends to resume. A recommendation during the ladder
    starts it over, once.
  - The activation is good and the engine does not start: after three such tries (`resume_starts`) he is told in the same
    moment, not after the rest of the ladder. The count is for one interruption with the app not active. With the app open,
    and after an engine that failed with no interruption, the whole ladder is used.
  - `resume_order`, `resume_starts` and `resume_deactivate` come from the Mac (bridge.md, Tuning) and hold from the next try.
    `engine_first` with six starts is what build 101 did.
- **Time to act**: an app whose audio has stopped is soon suspended. `StandbyAllowance` holds a background task from the moment
  an interruption begins, before the input stops, until the microphone is back or given up. iOS allows about 30 s. The task
  is given back in its expiration handler too, and the next thing that happens asks for a new one.
- **A stall** (no buffer for 2 s, only zeros for 5 s) or a stopped engine restarts at once, then after 1, 2, 4 ... 30 s.
- **Positions**: `WakeEvent.phraseEnd` and `audio(from:)` count the samples this arming heard. They do not jump across an
  interruption. A reader a minute behind is ended, not handed a hole.
- **A wake** goes to `AppModel.converse(after:)` in `Device/StandbyEngine.swift`. It gives `standby.audio(after: wake)` to
  `VoiceCenter.runStandbyConversation(_:)` ("Conversation from Standby" above) and calls `standby.conversationEnded(_:)`
  once, whatever happened. Then the detector listens again from that moment on.
- **Keeping the app awake** means iOS no longer suspends it in the background. A loop in a view has to be tied to
  `scenePhase == .active`, or it runs all day.

Host suites: `StandbyState`, `StandbyRecipe`, `StandbyAudio`, `StandbyCenter`, `StandbyDiagnostics`, `StandbyResume`,
`StandbyDriver`, `StandbyIsland` (`HM_SWIFT_SUITE=<name> bash Tests/run-swift.sh`). The diagnostics suite reads its field lists out of
STANDBY.md, so the document and the app cannot drift apart. `StandbyResume` writes down every call of the way back, with a
phone that answers from a script. `StandbyDriver` runs the app's center with the driver's own text (`Device/StandbyEngine.swift`)
in it and stand-ins for the audio session and the engine calls. It compiles with build 101 too, where it lists every way back
that goes wrong: copy it and `run-swift.sh` there. Neither suite shows what iOS answers in the background.

Simulator, with the real center, engine and session (a Debug build; no Mac, models or speech service):

```bash
python3 Tests/StandbyProbe.py <new folder> --app "$APP" --udid "$(bash Tests/qa-sim.sh)"
```

`--case wake`, `interruption`, `background` and `away` select one. The app hears a WAV of seeded noise at the microphone's
own pace, and the probe compares a checksum of what a conversation read with the same slice of the file. Its flags are
`-HMStandbyArm`, `-HMStandbyScriptWake`, `-HMStandbyInterruptAt`, `-HMStandbyInterruptFor`, `-HMStandbyBeat` and the
environment's `HMStandbyWav`; Release has none of them. The interruption is the system's notification sent by the app itself, so it proves the handling
and not that iOS lets a real one be resumed.

`--case joined` runs everything at once, from the wake phrase to the spoken reply, with the app's own Standby in the
background: the real detector, taught with five takes, the real voice session and recognizer, and this tree's bridge on a
scratch home (`Tests/standby_bridge.py`), which answers two spoken questions with clips. The microphone is a recording made
by `Tests/standby_recording.py`, and what the phone plays is mixed into it, with the phrase in his voice in each reply. The
checks are in `Tests/standby_joined.py`. It takes three minutes:

```bash
python3 Tests/StandbyProbe.py ~/.hermes/cache/scratch/<new folder> --app "$APP" --udid "$(bash Tests/qa-sim.sh)" \
  --case joined --repeat 3
```

In every conversation the player must have the first sound within 0.5 s of the wake.

`--case deadmac` is the same with a Mac that answers nothing from before the first wake until 30 s after it (the scratch
bridge is stopped as a process, so it takes connections and is silent). That wake has to be over 8 s later with the falling
notes played to their last frame, and the second one has to be an ordinary conversation.

`--case lostquestion` has a Mac that falls silent in the moment his first question comes in, and never answers it. The
conversation has to be over 8 s after the question was handed over, with the falling notes. The Mac then works again, gets no
late copy of the question in 30 s, and the second wake has to be an ordinary conversation.

The new folder has to be under `~/.hermes/cache/scratch`, the only place the scratch bridge writes to. `--models <folder>`
names copies of `ctc/`, `vad/` and `parakeet-eou/`, which are put into the app if it has none. The Mac has to be fairly
idle: under a load of 150 a look takes two seconds, and the wake comes too late. The app's side is `-HMStandbyJoined`,
`-HMStandbyEcho` and the environment's `HMStandbyTakes`, all Debug simulator only.

**Only his phone can show**: that nothing sounds different while it is armed (P5), that an activation or an engine start
in the background is allowed after a real call, Siri or alarm (P1, P2, P4), that iOS keeps the app running for hours (P3),
AirPods and CarPlay routes, battery, heat and memory.

## Wake phrase settings

Settings › Voice › Wake phrase turns Standby on and teaches it his voice ([STANDBY.md](STANDBY.md), sections 7 and 9).
The section is not there unless the bridge lists `standby_v1`. While the Mac does not answer, only someone who has it on
still sees it, so that he can turn it off.

```
WakePhrasePanel          pure, `StandbySettings.swift`: facts in, the words and the one button out
WakePhraseStore          @MainActor @Observable, one for the app, so a download goes on when he leaves Settings
StandbyTeacher           end of `StandbyCenter.swift`: a lesson of five good takes
StandbySettingsSection   the section · `StandbyLabView.swift`: the teaching screen and the chat picker
```

- **The switch** asks for one missing thing at a time, each with one button, in the order of `StandbyNeed`: sign in, the
  phrase, the microphone, voice mode's speech model, the listening model, AI consent for the target chat, the Mac. The
  center arms after the last one, never before.
- **The phrase** is checked when he leaves the field. Another phrase forgets what he taught, and he is asked first.
- **A lesson** goes on where he stopped, or starts over once he has all five. One tap is one take, which ends 0.6 s after
  he stops talking or after 3 s (`WakeTakeEnd`, loudness only). Takes read the ring of the microphone Standby holds: no
  second input and no session call. With Standby off the lesson arms the same engine and lets go of it afterwards. The
  state machine's `teaching` flag keeps the detector stopped, so saying the phrase starts nothing. It listens from the end
  of the lesson on, and the last take is not heard again.
- **A take counts** when its spelling passes the phrase check and sounds like the typed phrase: `WakeEnrollment.likeness`,
  an edit distance over rough sounds, of at least 0.44. `run-app.sh` measured it (check `teaching`): it keeps 166 of 172
  spelled takes of the four spike phrases (96.5%) and 30 of 3,900 comparisons with other talk (0.8%). 48 more of the 220
  takes had no usable spelling to begin with (25 of 55 for "hey zorvax", 7 of 55 for "hey prometheus"); he says those again.
- **What stays** is text on this phone: `hm.standby.takes`, one spelling per good take, and `hm.standby.variants`, which
  follows from it. The sound is in memory until it is spelled. Nothing of it is logged or sent.
- **Deleting the listening model** turns the wake phrase off first.

`-HMStandbyDemo <scene>` (Debug builds, with `-HMDemo 1`) shows the section with a pretend phone, Mac and microphone around
the real center and teacher: `off`, `signin`, `microphone`, `denied`, `speech`, `model`, `consent`, `mac`, `downloading`,
`retry`, `untaught`, `teaching`, `listening`, `paused`, `failed`. `off` has everything still to settle, so its switch
starts the walk. `-HMSettingsScroll wakePhrase` scrolls to it.

Host suites `StandbySettings` (every state, missing item and scene), `StandbyCenter` and `StandbyState` (teaching) and
`WakePhrase` (the take rules). UI class `HMUIWakePhraseTests`; with `TEST_RUNNER_HM_SHOTS=<folder>` its `testShots` saves
every scene, light and dark. **Only his phone can show** how the model spells his voice and how often it then wakes.

With nothing pretended but the Mac and the voice (a Debug build, about three minutes, copies of the models where `--models`
points, and the app's data on that simulator is removed first):

```bash
python3 Tests/UI/wake_lesson.py <new folder> --app "$APP" --udid "$UDID"
```

A `say` voice stands in for the microphone and says the phrase all along. Two takes are taught while the wake phrase is off and
three while it listens. It passes when no conversation started before the last take, the lesson read the one microphone, the
phrase woke it right after and it listened again later, and nothing he taught was sent or kept as sound.

## What came from Zone

`App/Packages/ZoneCoreVoice` vendors PersonalVocabulary, PersonalWordMatcher, TextStyle (with
SpokenFormatting and TextJoiner) and InterruptionPolicy, without word lists; see its `VENDORED.md`.
Adapted, not copied: `VoiceAudioEngine` (Zone's `AudioCaptureEngine`: tap, 16 kHz conversion, 0 Hz retry
on route change, stall watch) and `VoiceModelStore` (Zone's `ModelProvisioner`: Application Support,
excluded from backup, free-space check). FluidAudio 0.17.7 is the version Zone pins.

## Not tested on a device

- Echo cancellation quality of voice processing on the shared engine (speaker, earpiece, Bluetooth).
- End-of-speech accuracy: VAD threshold 0.5, 256 ms frames, all three reply paces in real rooms.
- The recognizer's end-of-utterance on his voice: how soon after his last word it comes on the phone's CPU, how
  often it comes before a pause he talks through (`eou_resumed`, `eou_cancelled`), and whether the floors of
  500, 950 and 1200 ms cut him off. The Mac probe used synthetic speech; the simulator tests script the signal.
- Recognition accuracy (Parakeet EOU 120M), and the vocabulary pass with UITextChecker as the dictionary.
- Model download size and time (500 MB assumed for the space check), resume, first compile and load time.
- CPU-only inference speed, battery and heat.
- Memory with both models loaded.
- Background and lock-screen behavior (`audio` mode, models on the CPU while locked).
- Bluetooth routes (HFP headsets, AirPods switching, CarPlay) and route-change restarts.
- Barge-in timing and cough/echo rejection with real VAD output.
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
12. "Endpoint (hands-free)" names only the silence holds. From build 99 the recognizer's end-of-utterance can end
    a turn sooner, and the send's `voice` object carries two optional integers that the contract's wire section
    does not list (the bridge's latency rows already read them). Wording proposed, not edited in:
    - Phone behavior, Endpoint: after "30 seconds at most." add "The recognizer's own end-of-utterance may end
      the turn sooner, only when the words read as complete and after a floor of silence: Quick 500 ms, Natural
      950 ms, Patient 1200 ms. Speaking again before the deadline takes it back."
    - Wire, starting a voice turn: the optional field becomes
      `"voice": {"session": "vs_<hex>", "speech_end_to_send_ms"?: int, "hold_ms"?: int}`, followed by "The two
      integers are the phone's own timing, 0 to 59999 each. The bridge records them and ignores anything else."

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

## When Standby stops

He leaves it on all day, so no way of stopping may be silent. There are two notifications with the same words, "Wake phrase
stopped listening. Open Prometheus to turn it back on." One comes when the microphone did not come back after an interruption
("paused" below), the other for everything else ("stopped"). He never gets both for one stop, a tap opens the app, and Standby
never asks for the permission: without it only the settings screen tells him.

| What happens | What Standby does | What he is told |
|---|---|---|
| iOS suspends or ends the app | Nothing can run | "Stopped", 10 to 20 minutes later |
| An interruption or a call is over | Resumes in place: at once, then after 0.3, 1, 3, 10, 30 s | "Paused" when no try is left: after the ladder, or at once after the third engine that does not start |
| It is said to be over and something still has the microphone | The same, then one try every 60 s and at each recommendation of iOS | "Paused", once, after the ladder |
| iOS never says that an interruption is over | One try every 60 s, none during a call | Nothing if one works, else "stopped" |
| iOS suspends the app during a call and never says that the call ended | Asks whether it is over, each minute and when he opens the app, and then resumes | "Stopped" if the app did not run again in time |
| Every look of the detector fails for a whole heartbeat, or it does not answer | Loads its models anew, once. If the next heartbeat is the same, it ends | "Stopped", at once |
| The microphone gives only exact zeros | Restarts the input (P8). Such a heartbeat does not count | "Stopped", within 30 minutes |
| A wake finds no chat to talk in | Looks at what is missing. It ends if that is his to settle: sign-in, consent, microphone, models | Two falling notes, and "stopped" if it ended |
| He turns it off, signs out or changes the Mac | Ends | Nothing: he knows |

- "Stopped" is one pending notification, two heartbeats ahead (`beat_every_s`, so 20 minutes). It is set with the microphone
  and moved by every heartbeat, so it comes by itself when nothing runs any more. Once Standby listens again, a copy that
  was shown is taken back. The state machine asks for it as a value (`StandbyAlarm`); `StandbyNotices` in
  `Device/StandbyEngine.swift` carries it out. The Live Activity goes out of date at the same moment and by the same value
  ([the wake phrase's Live Activity](../system-surfaces.md#the-wake-phrases-live-activity)).
- The try every 60 s needs a running app. When the audio stops, iOS gives the app about 30 s and may then suspend it. The tries
  go on when something else wakes the app, and the notification covers the rest.
- In the log: `error` at `detector` with `look` (looks failed) or `hang` (no answer), `error` at `conversation` with `nrdy` (no
  chat), `disarm` with `failed` or `not_ready`. A failed try of the 60 s kind writes no row.
- Tests: `StandbyState`, `StandbyCenter` and `WakePhrase`. With the real models on the Mac, a gate and a phrase model that refuse
  to run: `Tests/WakeProbe/run-app.sh <spike folder> <new folder> failures`.
