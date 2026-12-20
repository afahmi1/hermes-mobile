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
