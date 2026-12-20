# Voice mode contract v1 (phone and bridge)

## Goal, in Abduel's words
"I want to add a full voice chat to this app, much like native Claude or ChatGPT apps but with
better voice models and can work within chat and code simultaneously."
"Implement it in this app, and then set it up such that it learns overtime."
"Leverage what Zayd has built in Zone."

The unit he acts on: one spoken exchange inside a Prometheus chat, hands-free.
The artifact he walks away with: the same chat thread, with his spoken turns and the agent's
replies in it as normal messages, and the agent's work (tools, code) carried on as usual.

## How it works
1. The phone listens with an on-device recognizer and decides when he has stopped talking.
2. The transcript is sent as a normal turn in the open chat, marked as a voice turn.
3. The bridge feeds the reply's text, as it streams, to the Mac speech service (PrometheusVoice,
   `http://127.0.0.1:9145`, its own repo and contract) and relays the audio to the phone.
4. The phone plays it. If he talks over it, playback stops at once and the new words become a
   stop, a steer of the running turn, or a new turn.
5. While tools run with no reply text, the bridge speaks progress lines. It speaks no acknowledgement.

Nothing about how text turns work changes. A phone without voice mode, or a bridge without the
speech service, behaves exactly as today.

## Fences (every run)
- Work only in your own git worktree. `~/HermesMobile` is the code the live bridge runs: never
  edit, build, or switch branches there.
- Never touch the live system: the LaunchAgent `local.abduel.hermes-mobile`, port 9131, port
  9145, port 10001 and `tailscale serve`, `~/.hermes/mobile`, `~/.local/share/hermes-mobile`,
  `~/.hermes/config.yaml`. No `launchctl`, no `Bridge/install.sh`, no pushes, no PRs.
- Python tests start with `import _isolation` and run with `HERMES_MOBILE_STATE_DIR` and
  `TMPDIR` set to fresh directories outside the checkout. Ports come from the OS (port 0) or the
  environment; no port number literal in a test.
- `~/Developer/zone` and `~/PrometheusVoice` are read-only references.
- Only the app half may use the simulator (`Tests/qa-sim.sh`). Never create another simulator.

## File ownership
- Bridge half: `Bridge/bridge_voice.py` (new), the smallest possible edits to
  `Bridge/bridge_turns.py` and `Bridge/hermes_mobile_bridge.py`, `Tests/test_voice_*.py`,
  `docs/voice/bridge.md`.
- App half: everything under `App/`, `Tests/*.swift`, `Tests/UI/`, `docs/voice/app.md`.
- Planner: this file, `docs/voice/fixtures/`, `Tools/voice/`. Neither half edits these or
  `README.md`.

## Wire: capability
`GET /m/capabilities` lists the feature `voice_v1` only while the speech service answers
`GET <PVOICE_URL>/health` with `model_loaded: true` (`PVOICE_URL` env, default
`http://127.0.0.1:9145`; cache the answer for 5 seconds; a 1 second timeout; never an error to
the phone). The app shows no voice entry point without it.

## Wire: routes (all behind the existing bearer check)
| Route | Body | Reply |
|---|---|---|
| `POST /m/voice/sessions` | `{"voice"?, "tone"?}` | `{"voice_session": "vs_<hex>", "rate": 24000, "format": "s16le", "channels": 1}`; 503 `{"error"}` when the speech service is down |
| `GET /m/voice/sessions/<vs>/audio` | none | the framed stream below, open for the life of the voice session |
| `POST /m/voice/sessions/<vs>/attach` | `{"turn_id"}` | `{"ok": true}`; speak that running turn's reply from now on; 404 for an unknown turn |
| `POST /m/voice/sessions/<vs>/barge` | `{"utterance_id"?, "heard_ms"?}` | `{"ok": true}` |
| `POST /m/voice/sessions/<vs>/say` | `{"text", "kind"}` with kind `status` or `notice` | `{"ok": true}` |
| `POST /m/voice/sessions/<vs>/feedback` | `{"signal", "utterance_id"?, "note"?}` | `{"ok": true}`; 400 for an unknown signal |
| `DELETE /m/voice/sessions/<vs>` | none | `{"ok": true}` |

Unknown `<vs>`: 404. A voice session belongs to the device token that made it; another device
gets 404. A session with no audio reader for 120 seconds is closed.

Signals: `interrupted`, `repeat`, `thumbs_up`, `thumbs_down`, `misheard` (the speech service's
names, relayed unchanged).

## Wire: starting a voice turn
The existing send request gains one optional field: `"voice": {"session": "vs_<hex>"}`.
With it the bridge (a) submits the turn with `voice_turn: true`, plus `interrupted: true` when
the previous spoken reply on that voice session was cut by a barge, and (b) attaches the voice
session to the new turn before its first event, so no text is missed. The reply to the send
request is unchanged. An unknown or foreign session id is ignored and the turn runs as text.
The existing steer request gains optional `"spoken": true`, which the bridge passes on as
`voice_aside: {"spoken": true, "mode": "chained"}`.
The send fingerprint used for retry de-duplication must not change for requests without `voice`.

## Wire: the audio stream
`Content-Type: application/x-prometheus-voice`, `Cache-Control: no-store`,
`X-Accel-Buffering: no`, `Connection: close`, no `Content-Length`; written and flushed frame by
frame like the events stream.

Frame: 1 byte type, 4 bytes big-endian payload length, payload.
- type 1: UTF-8 JSON event
- type 2: PCM, signed 16-bit little-endian, mono, 24000 Hz
- any other type: skip the payload

Events (clients ignore unknown `type` values and unknown keys):
- `{"type":"sentence_start","index","utterance_id","turn_id","kind","spoken"}` before the audio of
  each spoken piece. `kind` is `reply`, `ack`, `progress`, `status`, `notice` or `prompt`.
  `turn_id` is absent for `say` lines.
- `{"type":"turn_end","turn_id"}` when everything that will be spoken for that turn has been sent.
- `{"type":"flushed"}` after a barge: everything before it that is still unplayed must be dropped.
- `{"type":"keepalive"}` at least every 10 seconds while idle.
- `{"type":"end"}` last, on delete or close.

One reader at a time; a new reader replaces the old one and starts from live. Audio is never
replayed: a dropped connection loses the rest of the current piece.

`docs/voice/fixtures/stream.bin` with `stream.expected.json` is the shared fixture. A parser fed
that file in any split (1 byte at a time, 7 bytes at a time, all at once) must produce exactly the
expected frames. Both halves test against it.

## Bridge behavior
- Spoken: assistant reply text only (`message.delta`). Never reasoning, tool output, status or
  notices. Only live events are spoken, never replayed or restored ones.
- A tool starting flushes the text gathered so far as one piece.
- Reply cap: after 60 spoken words in one turn, finish the current sentence, speak "The rest is
  in the chat.", and speak nothing more for that turn.
- Acknowledgement: none (v1.3, his order 2026-12-20: "it doesn't need to say one moment as it
  processes"). The `ack` kind stays in the wire format and is never sent.
- Progress: while a tool has been running 4 seconds or more with no reply text, speak one short
  progress line, at most one every 10 seconds, never the same line twice in a row, and none once
  reply text begins.
- Approval and clarify requests in a voice turn are spoken as one `prompt` line that says what
  is being asked and that the answer is on screen.
- `barge`: drop queued and in-flight speech at once, write `flushed`, mute the rest of the
  attached turn's reply (the text still lands in the chat), record `interrupted` feedback, and
  remember the cut for the next voice turn. The turn itself keeps running.
- The turn never waits on voice. Every call to the speech service has a 2 second timeout; on
  failure the bridge stops speaking that turn and the text turn is unaffected. The tap on
  `Turn.push` only enqueues and never raises.
- Timing numbers and lines come from the Hermes desktop app; the source list with quotes is in
  `~/.hermes/briefs/2026-12-19-voice/integration-design.md` (sections 5 and 7).

## Phone behavior
- Listening: on-device streaming recognition with partial text, end-of-speech detection, and the
  personal vocabulary pass from ZoneCore on the final text. Nothing he says leaves the phone as
  audio.
- Echo: capture and playback share one audio engine with voice processing on, so the phone does
  not hear itself. As a second guard, a final transcript that matches the last spoken text
  (similarity 0.6 or more, 10 characters or more) is dropped.
- Endpoint (hands-free): a pace he sets. Quick 600 / 1400 ms, Natural 1100 / 2200 ms (default),
  Patient 1800 / 3500 ms: the first when the words read as complete, the second when they trail
  off; 30 seconds at most. The bar shows the hold draining; speaking again restarts it. A tap
  sends at once. Hold to talk is the other mode: heard only while held, release sends, no timer.
- A tap on the bar's main control while it speaks stops the spoken reply, not the turn.
- Barge-in (v1.4): sound detected during playback never changes its volume. Once confirmed by
  300 ms more of voice and recognized words unlike the reply, the phone calls `barge` and drops
  unplayed audio up to `flushed`. A stop phrase or the touch control cuts at once.
- Playback (v1.4): an utterance starts once 250 ms of it is queued or it has ended. Audio queued
  when the engine restarts (route or configuration change, interruption) is kept and resumed.
  A Bluetooth headset plays replies over A2DP with the phone's microphone listening, unless
  "Use headset microphone" is on. With "Echo cancellation" off there is no voice processing and
  the microphone is ignored while a reply plays.
- What the words become (v1.1, settled from the app core's questions): a stop phrase alone
  ("stop", "cancel") stops the spoken reply and keeps listening; a goodbye ("bye", "that's all",
  "stop listening", "end the conversation") ends voice mode; "stop the task", "cancel that" or
  "never mind" while a turn runs stops the turn; anything else while a turn runs is a spoken
  steer, status questions included; a spoken steer that arrives after its turn ended is sent as
  a new voice turn; anything else is a new voice turn.
- "Say that again" re-speaks through `say` with kind `notice`.
- Voice mode lives inside the chat: the transcript, tool activity and code stay on screen and
  keep updating while he talks. Spoken turns appear as normal messages.
- Interruptions (a call, an alarm, a route change) pause the session and it resumes listening
  after; the app keeps the session alive with the screen locked (`audio` background mode).
- Feedback: a control on a spoken reply for "sounded wrong" sends `misheard`; "say that again"
  sends `repeat` and re-speaks through `say`.

## Out of scope for v1
Live Activity, CarPlay, Watch, on-device speech output when the Mac is unreachable, speaker
labels, languages other than English.
