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
- `Bridge/bridge_lane.py`, `Bridge/bridge_lane_context.py`: the fast voice lane (contract v1.4): mode,
  lean model, decision, `shadow` and `on` runners; the spoken-style prompt and per-chat history.
- `Bridge/bridge_lane_sink.py`: records a fast reply's exchange in the chat's Hermes transcript (`on`, only
  with `HERMES_MOBILE_VOICE_LANE_RECORD=1`), and lists or takes one out by hand.
- `Bridge/bridge_lane_drafts.py`: voice drafts (contract v1.4): the lean lane starts on the words before the send
  confirms them, in memory only, and the send adopts or discards it ("Voice drafts" below).
- `Bridge/bridge_standby.py`: the wake phrase's switch and tuning file. Its log is the kind `standby` of
  `Bridge/bridge_diagnostics.py` ("Standby" below).
- `Bridge/hermes_mobile_bridge.py`: capability and authenticated route dispatch, reuse
  of the SSE device-grant watcher, and the optional send hook.
- `Tests/test_voice_*.py`: shared binary fixture, fake chunked speech service, HTTP and
  gateway integration, and fake-clock policy. Test ports are assigned by the OS.

## Configuration and lifecycle

- `PVOICE_URL` defaults to `http://127.0.0.1:9145`. The fast voice lane adds four variables (below).
  `/m/capabilities` advertises `voice_v1` only with a loaded model, using a 1 s health
  timeout and a 5 s cache. Creation checks fresh health; synthesis starts lazily.
- Each attached turn or `say` line gets one upstream session, opened with its first text. Jobs on a phone session
  are ordered, audio PCM is unchanged, and sentence events omit upstream `raw`. A new
  reader replaces an existing reader without replay. A disconnect cancels current
  upstream work; the phone session can reconnect and receive new speech. With no
  reader for 120 s, it closes. Delete closes immediately and writes `end` to the reader.
- `barge` discards queued audio, writes `flushed`, mutes the attached turn, and attempts
  `interrupted` feedback. The next voice send carries `interrupted: true` once. The
  gateway turn is not stopped. Revoked device grants lose the audio connection.
- A sentence has 10 s for its first audio (`SPEECH_WAIT`), counted from when its text came, and that includes what the
  speech service takes to answer each call. A cold or busy service is late, not gone: his model once needed over 2 s,
  the limit then, and he heard nothing. Audio that stops half way gets 10 s too. After that the speech job ends and its
  text is never sent again, because the service may have taken it. While no audio is expected, the upstream body may be
  quiet for as long as Hermes works. Health, feedback and delete calls keep a 2 s timeout.
- Only the speech job waits. Transport, synthesis, and queue failures never fail the text turn or its SSE.
  Feedback relay failure returns 503, except barge still succeeds once local audio is cut.
- `voice_turn: true` uses Hermes's existing spoken-reply route. Hermes can pick
  `auxiliary.voice_chat` for that turn; the bridge does not choose or change models.
- When no sound of a reply could be made, the phone's stream still gets that turn's `turn_end`, with no audio before it,
  and nothing more is spoken for that turn. It comes with the first text when the service is gone, so before the text is
  complete, and 10 s after a sentence when the service stays silent. The turn's own events carry the whole text.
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
after a minute, 0.16 s when recent). When the Mac is short of memory it is far slower: 1.8 to 4.3 s for a
warm call within a minute of the last one (2026-12-25). The bridge warms speech as early as it can know that
he will need it: `POST /v1/warm` with `{}` when the phone reads its Standby tuning (it armed, or was opened),
when a voice session is created, and when a voice turn begins (`begin_send`). No timer keeps it warm.

- The call runs on a daemon thread. Nothing waits for it, and no session lock is held while it runs. Every
  error is swallowed. The config answer, create and send behave the same with or without it.
- It gets 30 s (`WARM_TIMEOUT`). The service stops a warm whose caller hangs up, so a short timeout leaves a
  cold model cold. The reply that comes meanwhile waits for the warm, then is spoken.
- Only one warm call is in flight at a time. A turn that starts while one is out shares it.
- An HTTP 404 (an older service) stops warm calls for 10 minutes, then the bridge tries again. Nothing else
  does: after a timeout or a refused connection the next session, turn or config read calls again.
- The service answers `{"ok": bool, "skipped": bool, "ms": float}`. `ok` true and `skipped` false is `warmed`,
  `skipped` true is `skipped`. No answer in time is `timeout`, anything else is `unavailable`.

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
  service, once it opened a session for it), `speech_first_pcm` (first PCM read back), `phone_first_pcm_queued` (PCM put in the
  attached reader's queue), `phone_first_pcm_written` (PCM written and flushed to the phone's
  audio socket), `turn_finished` (terminal gateway event).
- `tools`: tools started. `reply_chars`: reply characters sent to speech. `sentences`: reply
  sentences the speech service returned.
- `phone_pcm`: `written`, `queued` (queued, never written) or `none` (no audio was made, or no reader
  was attached, so the bridge dropped it; it never replays). `speech_error` says which.
- `speech_error`: why a reply was not spoken, or not to its end. Left out for a spoken reply, and for a turn
  without reply text whose speech job did not fail. One of (`SPEECH_ERRORS` in `Bridge/bridge_latency.py`):
  - `timeout`: the speech service was there and sent no audio for 10 s, or did not answer a call in that time.
  - `refused`: nothing listens on its port. `status`: it answered with an HTTP error.
  - `stream`: its audio broke off or made no sense.
  - `stopped`: he talked over the reply, or the phone closed or lost its stream, before the first sound.
  - `unread`: the audio was made, and no phone was reading it. `empty`: the text had nothing to say in it.

  The first four also stand beside `phone_pcm: written`: the reply was cut short. The bridge's log gets one line
  for each such turn, without any of its text (`grep ' voice: ' ~/.hermes/mobile/bridge.log`):
  `2026-12-25 09:19:31 voice: the reply of turn_e8a1... was not spoken: refused` (or `was cut short: ...`).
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
  warm call was made or skipped for back-off. `speech_warm` is `warmed`, `skipped`, `timeout`, `unavailable`
  or `pending` (had not returned when the row was written). `speech_warm_ms` is the service's
  `ms`, rounded, and only appears once the call returned.
- `lane`, `lane_error`, `lane_recorded`, stage `lane_first_text`: the fast voice lane, only when its mode
  is not `off`. See "Fast voice lane" below.
- `draft`, `draft_lead_ms`: voice drafts, only while drafts are on. See "Voice drafts" below.

Read it: `python3 Bridge/bridge_diagnostics.py --kind voice-latency [--path FILE] [--days N] [--json]`
prints the last 20 turns as a table (ms since request_received, `-` for a stage that did not
happen, then `unspoken` (the `speech_error`; `?` is a reply without sound in a row from before there was one)
and the `warm`, `lane` and `draft` labels), then median and worst for: request to first
text, first text to first sentence ready, first sentence ready to first PCM from speech, that to the
first PCM written to the phone, and request to the first PCM written to the phone. Turns missing
either end of a gap are skipped for it. The last line counts the replies that were not spoken, by reason.

Limits: `first_event` is stamped when the bridge loop handles an event, so it cannot be earlier
than `prompt_submitted`. `speech_first_pcm` can be a progress line, not the reply. A turn
attached through `/attach` instead of sent with a voice session has no request time and no row.

## Fast voice lane

Contract: `docs/voice/CONTRACT.md`, "v1.4: fast lane and drafts". A conversational voice turn gets a
lean, tool-free, streaming reply instead of a full agent turn; a task hands off to the agent in the
same turn. Code: `Bridge/bridge_lane.py`, `Bridge/bridge_lane_context.py`, `Bridge/bridge_lane_sink.py`.
Tests: `Tests/test_voice_lane.py`, `Tests/test_voice_lane_sink.py`.

### Turning it on and off

Four service settings. `Bridge/install.sh` carries them like every `HERMES_MOBILE_*` variable
(`Bridge/install_env.py`: the installed values are kept, your environment wins, an empty value removes one):

    HERMES_MOBILE_VOICE_LANE=shadow \
    HERMES_MOBILE_VOICE_LANE_PROVIDER=anthropic \
    HERMES_MOBILE_VOICE_LANE_MODEL=claude-sonnet-5-5 \
    Bridge/install.sh

- Off: `HERMES_MOBILE_VOICE_LANE= Bridge/install.sh` (removes it; `off` is the default). Any value
  other than `shadow` or `on` reads as `off`. The other two can stay.
- `HERMES_MOBILE_VOICE_LANE_RECORD=1` lets `on` answer: each fast reply is then written into the chat
  ("Recording a fast reply in the chat" below). Unset (the default) or any other value, the bridge has no
  sink that can record and `on` behaves exactly as `shadow`. To turn the lane fully on:
  `HERMES_MOBILE_VOICE_LANE=on HERMES_MOBILE_VOICE_LANE_RECORD=1 Bridge/install.sh`.
- Provider and model are both required. Without them no lean call is made and the row says
  `lane_error: unconfigured`. The lane never reads or changes a chat's own model, effort or pick, and
  does not use `auxiliary.voice_chat`.
- The lean client is Hermes's own (`agent.auxiliary_client.resolve_provider_client`, its stored
  credentials), streamed by the bridge with thinking off. It is built at bridge start: a cold import
  took 1.8 s. In `off` nothing is imported or built.

### Modes

- `off`: v1.3 exactly.
- `shadow`: the voice turn runs as v1.3. After the agent drive is scheduled, a daemon thread makes one
  lean call with the same words. It pushes nothing, speaks nothing and writes to no chat; it never
  joins or delays the turn. Budget 6 s, one lean call in flight per chat.
- `on`: needs an `ExchangeSink` that can record the exchange in the chat (`bridge_lane.SINK`,
  `can_record(chat, submission_id)` and `record(chat, submission_id, user_text, reply_text, model)`). The
  default sink cannot, so `on` behaves as `shadow` until `HERMES_MOBILE_VOICE_LANE_RECORD=1` installs the
  recording one (`bridge_lane_sink.SessionExchangeSink`). With it, the lane answers through the turn's
  own events (`run.started` with `lane: "fast"`, `message.delta`, `run.completed`), so the voice tap
  speaks it like any reply, and the sink is called once, just before `run.completed`.
- Any model failure, including a timeout, pauses lean calls for 10 minutes. Paused, cold or busy:
  the turn runs as the agent turn.

### Decision and handoff

- The first 16 characters of every lean reply are held. `<<AGENT>>` hands off as soon as it is complete
  (smoke: 230 to 300 ms sooner than waiting for the stream to close).
- Then text goes out in whole sentences, each checked first. A reply that claims a finished action
  or promises one (`bridge_lane.ACTION_RULES`: "I've checked", "I sent", "Done.", "let me check",
  "one moment" and the like) hands off. In the first sentence nothing lean was shown or spoken; later,
  the sentences already spoken stay and the agent's reply follows in the same turn.
- A handoff drives the same turn object with the original words: one `prompt.submit`, the same
  turn id, one `run.started` (`lane: "agent"`), no new event.
- No lean call for typed sends, attachments or project turns.
- No first sentence 4 s after the call starts: handoff. Once text went out, a 4 s stall ends the reply there.
- Stop while the lean reply owns the turn: `run.cancelled` with what was said, nothing recorded.
- Receipts gain a `lane` column: `fast` while the lean reply owns the send (a restart then closes
  it with `run.failed`, "The bridge restarted during this voice reply. Say it again.", and never
  drives it as an agent turn), `handoff` once the agent owns it (a restart re-drives it like any
  send). A finished fast reply is journaled `run.completed`; a retry returns the same turn.

### Recording a fast reply in the chat

`HERMES_MOBILE_VOICE_LANE_RECORD=1` installs `bridge_lane_sink.SessionExchangeSink` when the bridge starts.
Code: `Bridge/bridge_lane_sink.py`. Tests: `Tests/test_voice_lane_sink.py`, on a temp state.db made
through Hermes's own `SessionDB`. They skip, saying why, when Hermes cannot be imported, so run them with
Hermes's interpreter (`source Bridge/hermes-python.sh && hermes_python`).

- When: a finished fast reply only, once, just before its `run.completed`. A reply cut short after
  sentences went out (a 4 s stall, a model error, a fault) ends there and records what was said. A
  handoff (also a failure before any sentence went out), an action claim, a Stop and every `shadow` turn
  record nothing; an agent turn writes its own rows.
- What: in the chat's state.db (the profile's Hermes home), the user row (his words) then the assistant
  row (the reply he heard), in one transaction through Hermes's storage interface, never SQL. Both carry
  `display_metadata` `{"voice_lane": "fast", "model": <lane model>}` and `message_uid`
  `voice-lane-<submission_id>-user` and `-reply`. Nothing else: no tool rows, usage, cost, title, event
  or gateway call.
- Who sees it: Hermes reloads the transcript at the start of every agent turn, so the next turn's model
  request holds the pair in order, also with a cached agent. The phone's and the desktop's pages show both
  rows once on their next read; no live event announces them. Search finds them.
- Busy chats: `can_record` (before the lean call) and `record` (again, before writing) say no when the
  chat is missing, the bridge runs another turn in it (`bridge_turns.lane_chat_busy`), or Hermes has an
  agent turn queued or running there (a pending admission or a live turn lease in state.db). `record`
  writes only while it holds the chat's turn lease, the lock every agent turn holds from its transcript
  load to its flush, so a turn that starts during the write waits a few milliseconds and then sees the
  pair. When `can_record` says no, that turn runs as in `shadow`.
- Retries: Hermes does not deduplicate on `message_uid`, so `record` first looks for the send's two uids
  among the chat's newest 64 rows; a retry finds them and writes nothing.
- Failure: `record` returns false and writes nothing; it never raises into the turn. The reply is still
  spoken and stays in the lane's own history. The latency row says `lane_recorded: no`.
- Off again: `HERMES_MOBILE_VOICE_LANE_RECORD= Bridge/install.sh`; `on` then behaves as `shadow`. Pairs
  already recorded stay in their chats.

Take a pair out by hand (Hermes's interpreter; `--home` is the profile's Hermes home, by default
`HERMES_HOME`, else `~/.hermes`; another profile's is `~/.hermes/profiles/<name>`):

    source Bridge/hermes-python.sh && hermes_python
    "$PY" Bridge/bridge_lane_sink.py list <session_id>
    "$PY" Bridge/bridge_lane_sink.py remove <session_id> <submission_id>

`list` prints each recorded pair's submission id, words and reply. `remove` marks both rows rewound
(Hermes's `messages.deactivate_message`; nothing is deleted) under the same turn lease, and exits 1 without
a change while an agent turn is queued or running. After it, the next agent turn, the phone, the desktop
and search no longer see the pair; the session's `message_count` still counts it. When the pair is the
newest exchange, `/undo` in the chat does the same through Hermes. A pair already folded into a compaction
summary cannot be taken out on its own.

### Row fields and the shadow file

- `lane`: `fast`, `handoff` or `agent` (`on`); `shadow_fast` or `shadow_handoff` (`shadow`).
- `lane_error`: `action_claim`, `action_promise`, `late_sentinel`, `empty`, `timeout`, `model_error`,
  `fault`, `busy`, `unavailable` (paused), `cold`, `unconfigured`, `pending` (no shadow decision yet
  when the row was written).
- `ms.lane_first_text`: the lean model's first text, ms since `request_received`.
- `lane_recorded`: `yes` or `no`, only on a fast reply's row (`lane: fast`): whether its exchange went into
  the chat ("Recording a fast reply in the chat" above). With the default sink no row is `fast`.

`<STATE_DIR>/voice-lane-shadow.jsonl` (`~/.hermes/mobile/` by default, 0600, newest 200 lines) is kept
out of `diagnostics/` because it holds his words and the lean reply. One line per voice turn, written
when the agent turn ends: `t`, `words`, `decision`, `lane_error`, `reply` (first 200 characters),
`lean_first_text_ms`, `lean_total_ms`, `agent_first_text_ms`, `agent_tools`, `agent_end`, `cold`,
`provider`, `model`. Read it with `python3 Bridge/bridge_lane.py [--path FILE] [--last N] [--json]`:
the last turns, then a summary. `fast_but_agent_used_tools` counts tasks the lean model would have
answered; `sentinel_but_agent_used_no_tools` counts chats it handed off.

Smoke check (2026-12-20, 10 real calls, `claude-sonnet-5-5`): 10 of 10 right lanes. First text
563 to 2634 ms, median 777 ms; a fast reply's first sentence was out by 750 to 2910 ms.

## Voice drafts

Contract: `docs/voice/CONTRACT.md`, "v1.4: fast lane and drafts", "Drafts". After 350 ms of silence the phone sends
the words it has so far; the bridge starts the lean lane on them at once, before the send confirms them. Code:
`Bridge/bridge_lane_drafts.py` (a draft is the lane's own `LaneRun`, started without a turn). Tests:
`Tests/test_voice_drafts.py`.

### When drafts exist

Only while the lane is effectively `on`: `HERMES_MOBILE_VOICE_LANE=on`, a provider and model, and
`HERMES_MOBILE_VOICE_LANE_RECORD=1` (the condition that keeps `on` from acting as `shadow`). Then `/m/capabilities`
lists `voice_draft_v1`. Otherwise the capability is absent and both routes answer 404 ("Voice drafts are off.").
Nothing else to set.

### Routes

- `POST /m/voice/sessions/<vs>/draft` `{"draft_id": "vd_<16 hex>", "profile", "session", "text"}` answers 202
  `{"draft_id"}` at once; the lean call runs on its own daemon thread. 404: an unknown voice session or another
  device's. 400: a bad `draft_id`, an unknown bot, a bad chat id, or words that are empty, only punctuation or over
  2,000 characters. 409 `{"error"}`, and no draft: the chat has a turn running, it is a project or persona chat (the
  lane's deterministic agent case), the lane is paused after a model failure, the lean client is still warming up
  (the refused draft starts the warm-up), or four drafts already have a lean call in flight. A retried POST (same id
  and words) keeps the running draft.
- `DELETE /m/voice/sessions/<vs>/draft/<draft_id>` answers `{"ok": true}` always. It drops only this device's open
  draft with that id: the lean stream is closed and what it produced is dropped.

### What a draft holds and when it dies

- Memory only: the words, the lean decision (`pending`, `fast`, `handoff` for the sentinel, `error` for a lane
  error) and the checked sentences released so far. No turn, turn event, journal or receipt row, gateway call, sink
  call, speech request or PCM frame.
- One per voice session: a new draft replaces and cancels the old one. At most four lean calls from drafts at once
  across the bridge; a draft whose call ended stays open but no longer counts.
- It dies 10 s after it was opened (an unfinished call ends there; that is not a model failure, so the lane is not
  paused), on DELETE, when its voice session ends, when any send starts in its chat or from its voice session, and
  when the bridge stops (nothing is written, so a restart starts empty).
- No draft audio: nothing goes to the speech service until a send adopts the draft.

### The send

Every send ends the open drafts in its chat and voice session. A send whose `voice.draft` names one uses it only when
all hold: the same voice session (the draft is taken from the send's own), the same chat, the same words with case,
punctuation and whitespace ignored (Unicode NFKC first: "Hey, what's up?" matches "hey whats up", and "a part"
matches "apart"), under 10 s old, and the chat idle (no bridge turn running, and the sink can record there, so Hermes
runs no agent turn in it). Attachments and project or persona turns never use one.

- Used while `pending` or `fast`: the turn adopts the draft's lean run. What it already released is pushed through
  the turn's own events at once (`run.started` with `lane: "fast"`, then the `message.delta`s, in order) and the rest
  streams as it arrives. The voice tap speaks it like any reply, the sink records the exchange just before
  `run.completed`, and Stop, a late handoff, a stall and a restart behave exactly as for a lean reply the send started
  itself. The send waits for nothing.
- Used after `handoff` or `error`: the send drives the agent turn at once with its own words: one `prompt.submit`,
  `run.started` with `lane: "agent"`, no second lean call. Nothing the draft released is shown or spoken.
- Not used (other words, another chat, too old, an unknown id, a busy chat): the draft is dropped and the send runs
  as if it never existed, with its own lean call.
- Nothing a draft does can delay or fail a send. Using one is a lock and a few comparisons, and a fault in the draft
  code leaves the send on its normal path (tested with a hanging model and with injected faults).

### Row fields

- `draft`: `used`; `mismatch` (the send named a draft and did not use it, for any reason); `none` (it named none).
  Only on voice sends while drafts are on.
- `draft_lead_ms`: for a used draft, how long before `request_received` its lean call started.
- A used draft's `ms.lane_first_text` is 0 when the lean model's first text was ready before the send arrived.

## Standby

Contract: `docs/voice/STANDBY.md` (it comes to `main` with the app half), sections 5, 9, 10, 14 and 15. The phone
listens for a wake phrase in the background. The bridge's part is a switch, a log of what Standby did, and a small
tuning file. Code: `Bridge/bridge_standby.py` (switch, tuning) and `Bridge/bridge_diagnostics.py` (kind `standby`).
Tests: `Tests/test_standby_*.py`.

### The switch

`on` writes a flag, `<STATE_DIR>/standby.on` (0600), and `off` removes it. The bridge looks for it at every request, so
neither needs a restart or an install. The phone sees the change the next time Prometheus is opened. For example:

    $ python3 Bridge/bridge_standby.py on
    Standby is on: the flag /Users/you/.hermes/mobile/standby.on.

- `HERMES_MOBILE_STANDBY=1` in the service's environment is the same switch, and either one is enough:
  `HERMES_MOBILE_STANDBY=1 Bridge/install.sh` sets it, `HERMES_MOBILE_STANDBY= Bridge/install.sh` removes it. That
  changes the service's definition, and `off` does not undo it.
- `show` says whether the switch is on and which of the two made it so. The environment it reads is the installed
  service's, or the shell's own when that service uses another state folder.
- On, `/m/capabilities` lists four more features whenever it lists `voice_v1`: `standby_v1` (the app shows the
  wake phrase at all), `standby_diagnostics_v1` (`POST /m/diagnostics/standby`), `standby_diagnostics_v2` (the same
  route takes reports of version 2, below) and `standby_config_v1` (`GET /m/standby/config`).
- Off (no flag, and no variable or any value but `1`), none of the four is listed and both routes answer what any
  unknown route answers: 404 `{"error": "not found"}`.
- The routes follow the switch alone. A phone that is already armed keeps reporting while the speech service is down.

### The log

One post holds 1 to 24 rows and at most 4096 bytes. The events, their fields and the allowed words are contract section
10, and `STANDBY_EVENTS` in `Bridge/bridge_diagnostics.py` is that list. `Tests/test_standby_contract.py` compares the
two, and the tuning limits, with the contract's own text once that file is in the tree (`HM_STANDBY_CONTRACT=<file>`
points it at a copy).

- One unknown event, field or word, one wrong type or one number out of bounds refuses the whole post (400), and nothing
  of it is stored. The only strings outside the fixed lists are `recipe` (at most 24 lower-case letters, digits and
  underscores) and `fourcc` (4 printable ASCII characters).
- Bounds the contract leaves open: `t` within a day of the Mac's clock, `score` -100 to 0, look times 0 to 60000 ms,
  `code` any 64-bit integer, `secs` up to a day, `up` up to a year. `t`, counts, steps and codes are whole numbers; a
  measurement may have decimals.
- Each row is one line of `<STATE_DIR>/diagnostics/standby.jsonl` (0600): the bridge's own time as `received`, then
  `arm`, `version` and `build`, then the row. The other kinds call that time `at`; here `at` is a field of the `error`
  rows.
- The file is trimmed to its newer half past 4 MB, a cap of its own (the other kinds keep 512 KB). That is 40 to 80 days
  of being armed at the default beat of 10 minutes, and 4 to 8 days at `beat_every_s=60`.
- A post the phone repeats after a lost answer is stored twice. The reader counts equal rows once.

#### Version 2

A report says its version (`v`). Version 1 is the list above and nothing else, so a phone sends `"v": 2` only to a bridge
that lists `standby_diagnostics_v2`. Version 2 takes every row of version 1 and adds these (`STANDBY_ADDED`), all numbers
or listed words:

- `intr`: what iOS said about an interruption. iOS 27 says everything twice, in the notification it always had and in two
  new ones, so one row holds both. `old` (`began`, `ended`) and `new` (`inactive`, `recommendation`) name the ones that
  came. With `began`: `reason`, and `suspended` if iOS still sends that key. With `ended`: `resume`, the should-resume
  option. With `inactive`: `src` (`app`, `system`, `other`), who ended the session, and `why`, its reason. With
  `recommendation`: `rec` (`should_resume`, `should_not_resume`, `other`).
- `reason` and `why` are the SDK's reasons: `default`, `app_was_suspended`, `built_in_mic_muted`, `scene_was_backgrounded`,
  `route_disconnected`, `device_unauthenticated`, `other`. None of them names a call, Siri or an alarm.
- `try`: one call of one try to get the microphone back. `step` (0 to 5, the ladder's), `call` (`activate`, `start`,
  `deactivate`), `ok`, `ms`, and for a failure `code` and `domain`: `osstatus` (NSOSStatusErrorDomain, the audio session's),
  `avfaudio` (com.apple.coreaudio.avfaudio, the engine's) or `other`. `order`, `starts` and `deact` are the tuning in force.
- Both have what was so at that moment: `app` (`active`, `inactive`, `background`), `other` (other audio played), `left`
  (seconds of background time, 0 to 999, 999 for no limit) and `since` (seconds since the interruption began).
- `n` on these two, `pause` and `resume` is the number of the interruption in its arming, from 1.
- `conv` has one more `why`: `no_audio`. The Mac ended a reply that had text, and none of its sound had come.

Read it: `python3 Bridge/bridge_diagnostics.py --kind standby [--path FILE] [--days N] [--json]`. For example:

    Standby: 2 armings, 29 rows, last 2026-12-24 05:46, Prometheus 1.1.1 (101)
      hours armed      2.17
      wakes            3, 2 followed by a message
      pauses           call 1, interrupted 1
      resume attempts  3, 2 worked (66.7%)
      battery          4.5% per hour, over 1.33 h off the charger
      stage 2          5.0% of the time
      look time        p50 70 ms, p90 95 ms
      peak memory      260 MB
      errors           engine !int x2, arm -10875 x1; 1 stall, 1 restart

    Interruptions
      2026-12-25 10:03:39, armed for 1 h 17 min: interrupted. Not back: gave up after 2 min 9 s, armed again after 14 min 58 s.
        iOS said at 0 s: began (default), iOS 27: inactive (system, default). app background, no other audio
        iOS said at 2 min 7 s: ended (should resume), iOS 27: recommendation (should_resume). app background, no other audio, 28 s of background time
        3 tries from 2 min 7 s to 2 min 8 s (activate_first, starts 3, deactivate never): activate ok x3 in 9 to 40 ms, start 'what' (avfaudio) x3 in 31 to 33 ms

    Ear test answers (sham: nothing was changed)
      par_mix, speaker: same 2, click 1, different 1 (quieter 1, thinner 1) | sham: same 1, click 0, different 1 (quieter 1)
      par_mix_hq, bt_a2dp: same 1, click 0, different 0 | sham: none

- Hours armed: from the `arm` row to the `disarm` row. If the first never arrived, `beat.up` says when it began; without
  the second (the app was killed, or is armed now) the last row ends it. Only hours inside `--days` count.
- Battery: the whole phone's drain, not Standby's share of it. It adds up neighbouring beats of one arming that are both
  off the charger, and leaves out a pair with a rise, which means a charge in between. Without such a pair it says
  `not enough data` (`null` and a `note` with `--json`), like stage 2, look time and memory without beats. The level
  comes in whole percents, so the number means little until the hours beside it are several.
- Stage 2 weighs each beat by the time it covers. Look time is the typical beat's p50 and p90, weighted by looks, so
  silent hours do not count as 0 ms.
- Interruptions: the last twelve, all of them with `--json`. The times count from the beginning of each. "Back" is a try
  that worked, "gave up" the `needs_foreground` pause, and "armed again" the next `arm` row, which is when he opened the
  app. Rows of version 1 do not say what iOS said, which call failed or how often: two equal rows of one second count once.
- Ear answers: both parts of the test together, by recipe and output.

### Tuning

    python3 Bridge/bridge_standby.py show
    python3 Bridge/bridge_standby.py set threshold=-0.5 cooldown_s=3
    python3 Bridge/bridge_standby.py set resume_order=engine_first resume_starts=6
    python3 Bridge/bridge_standby.py clear

- The keys and limits are contract section 14; `show` prints them with their values. `set` changes the keys it is given
  and keeps the others. An unknown key or a value outside its limits: a plain message, exit code 2, nothing changed.
- The file is `<STATE_DIR>/standby.json`, always replaced whole. The command finds the folder as the reader does:
  `HERMES_MOBILE_STATE_DIR`, else the installed service's, else `mobile` in the Hermes home.
- `GET /m/standby/config` answers `{"v": 1, "tuning": {...}}` from that file at every request, so no restart is needed.
  The phone asks when Standby arms and when Prometheus is opened while it is armed. A new `recipe` waits for the next
  arming with the app open. Asking also warms the speech model ("Speech warm-up" above); the answer does not wait for it.
- `{}` means the app's own defaults: after `clear`, and for a missing or broken file. After an edit by hand, `show`
  names what the phone will not get.
- `gate_close` must be below `gate_open`; one of them alone is judged by the app's own value of the other (0.35 and
  0.5). `set` refuses anything else, and a file that holds such a pair loses both keys on read.
- `recipe` takes the ids of contract section 5 only, which today is `par_mix`.
- Three keys say how the phone gets the microphone back after an interruption, from build 102 on (an older app ignores
  them). They count from the phone's next try, so nothing has to be armed again:
  - `resume_order`: `activate_first` (the app's default) activates the session and starts an engine only once that
    worked. `engine_first` is what build 101 did: an engine on the session as it is, then the activation, then a second
    engine. It is there for a comparison on his phone. With `resume_starts=6` it is build 101's behavior exactly.
  - `resume_starts` (1 to 6, whole; default 3): how many tries of one interruption may end with an activated session and
    an engine that does not start, while the app is not open. After the last one the phone gives up at once and tells
    him. An activation that iOS refuses does not count.
  - `resume_deactivate`: `never` (the default), or `after_failed_start` to release the session between such a try and
    the next one.
