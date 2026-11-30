# Notifications: why most finished turns never pushed, and how they work now

Investigated November 29 to 30, 2026, on frostbyte, from `~/.hermes/mobile/bridge.log`, `~/.hermes/state.db` and the
bridge and app code. Reported symptom: "They don't work unless I open the app. They don't tell me when tasks are actually
finished or anything relevant. If the app isn't recent they don't work."

## What was found

Over November 29, Hermes wrote **101 final replies** in desktop, T3 and phone chats (`state.db`, assistant rows with
`finish_reason` `stop` or `verification_required`, sources `local`/`gui`), the phone sent **51 turns** through the bridge
(`send-once` in `bridge.log`), and the bridge logged **20** `push delivered` lines. Four causes, in order of size:

1. **Only turns the bridge ran for the phone could ever push.** `bridge_push.Pusher.notify` was called only from
   `bridge_turns.Turn.push`. Turns started in the desktop app, T3, the CLI, cron, or by a background process or subagent
   reporting back never reach the bridge's turn objects, so about half of all finished turns had no code path to a push.
2. **An open stream counted as "watching".** `should_push` suppressed a push whenever the phone had an SSE stream attached
   to the turn and had not reported "away". iOS keeps that socket open on the Mac for minutes after it suspends the app,
   and the "away" report is a single best-effort POST from `scenePhase == .background` (never `.inactive`). Any report that
   failed to send, or a kill from the app switcher, left the bridge believing the app was in the foreground, with no
   expiry.
3. **A 35-second grace window that dropped pushes outright.** When the app reported "away but still following", the bridge
   skipped the push for 35 seconds on the theory that the app would post its own local notification, then set
   `turn.notified` anyway. If the app stopped receiving the stream before the reply ended (iOS suspends it after about
   30 seconds, and the app's local notification needs the stream), nothing was shown and the turn was never retried.
4. **Only the sending phone was told**, the text was always generic ("Your reply is ready."), approvals and questions had
   no time-sensitive interruption level, and every notification for a chat shared one `apns-collapse-id`, so a second reply
   replaced the first one silently.

Ruled out: token churn (102 `POST /m/push/token` over many hours is consistent with the app re-registering its token
on every cold start, which Apple recommends, and every registration replaces the device's one token row; `status.json` shows no APNs errors), and the APNs headers for replies
(`apns-push-type: alert`, `apns-priority: 10` were already right). Suppressed decisions were never logged, which is why
none of this was visible.

## How it works now

- `Bridge/bridge_push_watch.py` reads every bot's `state.db` read-only every 2 seconds. A turn holds a row in
  `session_turn_leases` while it runs; when the lease goes away (or expires), the turn is over and its last assistant text
  is announced. A final-looking row in a chat with no lease is announced after a 4 second quiet spell (quick turns,
  Hermes builds without leases). `verification_required` also appears mid-turn, so a held lease always wins.
- Background work reports back as a user row with `display_kind` `process_complete` or `async_delegation_complete`; the
  reply that follows is announced as a finished long task. A result with no reply within 2 minutes is announced alone.
- Turns the bridge runs or ran in the last half hour are left to `Pusher.notify` (`Pusher.claimed`), so nothing doubles.
- `bridge_push.decide` is the whole rule: a category the phone turned off is suppressed; the chat on screen is
  suppressed; everything else pushes. "On screen" is a lease the app renews every 4 seconds and the bridge forgets after
  10; the app reports leaving on both `.inactive` and `.background`.
- Every phone is told, each decided on its own. Title: the chat's title. Subtitle: the bot and what happened. Body: the
  first line of the reply, error or question. One `thread-id` per chat, one `apns-collapse-id` per event, badge = unread
  chats, `interruption-level: time-sensitive` for approvals and questions.
- When the bridge announces (`push_v2` capability) and the Mac can push, the app posts no local notification of its own.
- Every decision goes to `bridge.log` and `STATE_DIR/push/log.jsonl`; `hermes_mobile_bridge.py --push-log` prints them.

## Edge cases found in the audit (November 30)

Checked against the real `state.db` (all sessions, and a week of turn endings) and a 24 hour replay through the watcher:

- **Delegated subagents hide under ordinary sources.** 548 sessions with `_delegate_from` in `model_config` carry
  source `cli`, `desktop` or `tui`. They are skipped, like `source = 'subagent'`, along with hidden and archived chats,
  inactive rows and compression summaries.
- **A turn can end on text that isn't `stop`.** It can end on a tool-call message with text or a row with no finish
  reason. When a lease ends with nothing final-looking pending, the turn's last assistant text is announced.
- **Failures** are also recognized by `display_kind = 'failed_turn'` and "Operation interrupted:", and `length` counts
  as a finish.
- **A background result can arrive with its turn's lease already held** in the same tick. It is still a long task.
- **A database reset or replace** (cursor above `MAX(id)`) rewinds the cursor instead of going silent.
- **Reading a chat clears its badge** even when the app's read request lost a race at cold launch: an "on screen"
  report reads it too. A chat being read on another device does not become unread.
- **One `thread-id` per chat across compression segments.**
- **App:**
  - A notification tap jumps an already-open chat to its newest message.
  - Returning to a chat clears its delivered notifications.
  - A presence report that failed is retried when the app has moved on.
  - Settings says when iOS has notifications or badges turned off.

Replay result: 28 notifications over 24 hours (19 replies, 8 long tasks, 1 failure), none duplicated, none from
subagents or archived chats.

No Notification Service Extension: the payload already carries the text, so an extension would add a signed target and
a decryption step for nothing.

## Merge verification and delivery regressions

A three-way merge of the notifications branch and main at `3c59ed9` preserved the media implementation
and `docs/universal-media.md`. Comparing the two branch tips directly had counted main's additions as deletions.

- A restart after reading a reply, but before its quiet period or turn lease ended, discarded the reply.
  Background results waiting for a follow-up had the same problem. The watcher now saves outstanding message IDs
  and observed leases alongside its cursor and reads the content from Hermes again on startup.
- A lost background report could suppress alerts for 45 seconds. A visible app now renews presence every
  four seconds and an unrenewed report expires after ten.
- When one APNs environment returned `BadDeviceToken` and the other returned `DeviceTokenNotForTopic`,
  the bridge discarded a registration and reported the first error. It now uses the second response to decide
  whether to keep the token and records the environment that answered.
- A regression fixture with emoji in the title, subtitle and reply produced a 4,427-byte payload using JSON
  Unicode escapes. The bridge now sends UTF-8 JSON so the fixture fits the 4,096-byte APNs limit.

Reproduce these cases with Hermes' Python from `Tests` using `"$PY" -m unittest test_push test_push_watch`.
The tests use a temporary database, a recording APNs sender and a controlled clock.

## Reproduce the numbers

```bash
grep -c "push delivered" ~/.hermes/mobile/bridge.log
grep "^2026-11-29" ~/.hermes/mobile/bridge.log | grep -c "send-once"
sqlite3 -readonly ~/.hermes/state.db "select s.source, count(*) from messages m join sessions s on s.id=m.session_id
  where m.role='assistant' and m.finish_reason in ('stop','verification_required') and length(m.content)>0
  and m.timestamp between strftime('%s','2026-11-29 08:00') and strftime('%s','2026-11-30 08:00') group by 1"
sqlite3 -readonly ~/.hermes/state.db "select * from session_turn_leases"   # a row while a turn runs
```

Tests: `Tests/test_push.py` (decisions, presence expiry, prefs, badge, journal, tokens and 410 handling against a stub
APNs), `Tests/test_push_watch.py` (a stub `state.db`: leases, quiet spells, background tasks, compression, restarts) and
`Tests/ReplyDestinationTests.swift` (a tap routes to its chat).
