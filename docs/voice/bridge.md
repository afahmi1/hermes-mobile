# Voice bridge v1

`docs/voice/CONTRACT.md` owns the phone wire. Voice is optional; typed sends keep their
original gateway params, durable receipts, and fingerprints. Retrying any accepted send
returns its existing receipt, not a second speech job. Voice attachment is not durable.

## Module map

- `Bridge/bridge_voice.py`: stdlib HTTP client and health cache, device-owned session
  registry, framed reader/writer, upstream speech workers, and clock-driven speech policy.
- `Bridge/bridge_turns.py`: enqueue-only tap in `Turn.push`; live gateway events only.
  A spoken send attaches before the drive is scheduled. Steer passes `voice_aside` only
  for explicit `spoken: true`; replay and restored turns never trigger speech.
- `Bridge/hermes_mobile_bridge.py`: capability and authenticated route dispatch, reuse
  of the SSE device-grant watcher, and the optional send hook.
- `Tests/test_voice_*.py`: shared binary fixture, fake chunked speech service, HTTP and
  gateway integration, and fake-clock policy. Test ports are assigned by the OS.

## Configuration and lifecycle

- `PVOICE_URL` defaults to `http://127.0.0.1:9145`. No other new environment variables.
  `/m/capabilities` advertises `voice_v1` only with a loaded model, using a 1 s health
  timeout and a 5 s cache. Creation checks fresh health; synthesis starts lazily.
- Each attached turn or `say` line gets one upstream session. Jobs on a phone session
  are ordered, audio PCM is unchanged, and sentence events omit upstream `raw`. A new
  reader replaces an existing reader without replay. A disconnect cancels current
  upstream work; the phone session can reconnect and receive new speech. With no
  reader for 120 s, it closes. Delete closes immediately and writes `end` to the reader.
- `barge` discards queued audio, writes `flushed`, mutes the attached turn, and attempts
  `interrupted` feedback. The next voice send carries `interrupted: true` once. The
  gateway turn is not stopped. Revoked device grants lose the audio connection.
- Control calls and audio connection setup use a 2 s timeout. The live upstream body
  can be quiet while Hermes works; a 2 s stall when audio is expected cuts the speech
  job. Transport, synthesis, and queue failures never fail the text turn or its SSE.
  Feedback relay failure returns 503, except barge still succeeds once local audio is cut.
- `voice_turn: true` uses Hermes's existing spoken-reply route. Hermes can pick
  `auxiliary.voice_chat` for that turn; the bridge does not choose or change models.
- No acknowledgement: the bridge never speaks a line like "One moment." at the start of a
  turn, so the phone never receives a `kind: ack` piece. A turn with no reply text stays silent
  until a tool has run 4 seconds, then speaks a progress line, repeating every 10 seconds.

## Contract questions

- The 60-word cutoff is counted on streamed prose before the service expands numbers,
  abbreviations, etc. Exact post-normalization word counting would need a separate
  upstream contract. The bridge finishes the sentence, then speaks the chat pointer.
- If the transport drops and its upstream session is deleted, the rest of that speech
  job is lost. Reconnection receives the next job, not reconstructed later pieces of the
  interrupted job. Replacing a still-connected reader can hear later pieces live.

## Speech warm-up

The speech model is slow on the first sentence after idle (about 1 s after a long idle, 0.37 s
after a minute, 0.16 s when recent). The model that writes the reply takes longer than that, so
the bridge warms speech early: `POST /v1/warm` with `{}` when a voice session is created, and
again when a voice turn begins (`begin_send`).

- The call runs on a daemon thread with a 3 s timeout. Nothing waits for it, and no session lock
  is held while it runs. Every error is swallowed. Create and send behave the same with or without it.
- Only one warm call is in flight at a time. A turn that starts while one is out shares it.
- Any error or an HTTP 404 (an older service) stops warm calls for 10 minutes, then the bridge
  tries again. During that time the turn row says `unavailable`.
- The service answers `{"ok": bool, "skipped": bool, "ms": float}`. `ok` true and `skipped` false
  is `warmed`, `skipped` true is `skipped`, anything else is `unavailable`.

## Latency record

Each voice send (a `voice.session` the bridge knows) gets one row in
`<STATE_DIR>/diagnostics/voice-latency.jsonl` (0600, trimmed to its newer half past 256 KB,
`flock` plus an in-process lock for writers). No transcript, reply text, chat id or device name:
numbers and fixed labels only. Typed sends and unknown voice sessions record nothing.

The recorder is `Bridge/bridge_latency.py`. On the turn path a stage is one clock read and a
dict write that never raises. The row is written once, when the turn's speech job ends
(normal finish, barge, session close or reader disconnect). A failed write is swallowed and
counted in `write_failures` (cumulative since the bridge started).

Row fields:

- `v`: 1. `started_at`: wall-clock start, ISO 8601 UTC with ms.
- `ms`: stage name to whole ms since `request_received` (0), only for stages that happened:
  `request_received` (the send route read the request), `gateway_connected`, `prompt_submitted`
  (`prompt.submit` returned), `first_event` (first gateway event the bridge loop handled for this
  turn), `first_reasoning` (first `reasoning.delta` or `thinking.delta`), `first_tool_started`,
  `first_text_delta` (first visible reply text, not `<think>` text), `first_sentence_ready`
  (first reply write the policy emitted), `speech_request_sent` (first text sent to the speech
  service), `speech_first_pcm` (first PCM read back), `phone_first_pcm_queued` (PCM put in the
  attached reader's queue), `phone_first_pcm_written` (PCM written and flushed to the phone's
  audio socket), `turn_finished` (terminal gateway event).
- `tools`: tools started. `reply_chars`: reply characters sent to speech. `sentences`: reply
  sentences the speech service returned.
- `phone_pcm`: `written`, `queued` (queued, never written) or `none` (no reader attached, so
  the bridge dropped the audio; it never replays).
- `end`: `finished` if the turn finished while its speech job ran, else `cut` (barge, close, error).
- `phone_timing`, `speech_end_to_send_ms`, `hold_ms`: the phone may add these two integers to
  the send's `voice` object. Each is copied only if it is an int, at least 0 and under 60000;
  anything else is ignored and the send is unchanged. `phone_timing` is true if either was kept.
- `model`, `provider`: the route that answered the turn. Only a live `session.usage` event (sent
  while the turn runs) counts, because Hermes routes voice turns through `auxiliary.voice_chat`
  and puts the chat's own model back before `message.complete`. Left out when no live event came
  (short turns can finish before the gateway's one-second usage tick). Never guessed.
- `session_model`, `session_provider`: the chat's own setting, from the `prompt.submit` receipt or
  the usage on `message.complete`. It can differ from `model`. No extra request is made.
- `speech_warm`, `speech_warm_ms`: the result of this turn's speech warm-up, added only when a
  warm call was made or skipped for back-off. `speech_warm` is `warmed`, `skipped`, `unavailable`
  or `pending` (had not returned when the row was written). `speech_warm_ms` is the service's
  `ms`, rounded, and only appears once the call returned.

Read it: `python3 Bridge/bridge_diagnostics.py --kind voice-latency [--path FILE] [--days N] [--json]`
prints the last 20 turns as a table (ms since request_received, `-` for a stage that did not
happen), then median and worst for: request to first text, first text to first sentence ready,
first sentence ready to first PCM from speech, that to the first PCM written to the phone,
and request to the first PCM written to the phone. Turns missing either end of a gap are skipped for it.

Limits: `first_event` is stamped when the bridge loop handles an event, so it cannot be earlier
than `prompt_submitted`. `speech_first_pcm` can be a progress line, not the reply. A turn
attached through `/attach` instead of sent with a voice session has no request time and no row.
