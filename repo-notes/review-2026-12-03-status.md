# Status of the 2026-12-03 review findings, as of 2026-12-14

The findings are in `review-2026-12-03.md` (written against build 86, `f40ae44`). This file records what happened
to each one on current `main` (build 91 plus `64ecf65`, "Stop a stalled push hook from freezing every chat").

Most were fixed in `8436cea` ("Fix chat approvals, scrolling, notification delivery and gateway diagnostics for
1.0.4", build 87), which is an ancestor of `main`. Each of those fixes was re-read at its current location, since
later relay, model and scroll work touched several of the same files. Two findings were not fully closed and are
fixed on branch `fix-review-findings`.

| # | Severity | Outcome | Evidence on current code |
|---|---|---|---|
| 1 | High | Partly fixed in `8436cea`, finished here | `8436cea` made Approval and Thinking one sheet, which closed the case the review named. The same failure remained for every other chat sheet (Model & Effort, Send at, pins, commands, full-screen composer): iOS shows one sheet at a time, so an approval that arrived under one of them never appeared. Reproduced with a new UI test (timed out). Fixed in `c29d403`: an arriving approval closes the sheets that only show or pick something (the draft is kept), and waits for a recording, scan or pick in progress to close, then appears. UI `testApprovalArrivingUnderAnotherSheetIsShown` fails before, passes after. |
| 2 | High | Fixed in `8436cea` | `Pusher.announce` re-raises when a retry list is passed; `_send_queued` defers the original target set instead of settling. `test_push.py` retry tests. |
| 3 | High | Fixed in `8436cea` | `ChatView` freezes the eager tail only on entering `.reading`; `HeldEagerTail` (`ChatLanding.swift`) recovers a replaced id from the end. `LandingMathTests`, UI `testTapAtBottomKeepsNewReplyInEagerTail`. |
| 4 | High | Fixed in `8436cea` | `ThinkingSheet` uses `ThinkingReadingPosition` (viewport distance, growth vs. reader motion) instead of a lazy sentinel. `LandingMathTests`, UI `testThinkingStreamKeepsScrolledReadingPosition`. |
| 5 | High | Fixed in `8436cea` | `login()` evaluates the username and the password check separately, so scrypt runs for a wrong username too. `test_hardening` asserts the verifier ran once for a bad username. |
| 6 | High | Fixed in `8436cea` | Release builds default off (`ScrollDiagnostics.onByDefault`), Sample Mode and signed-out sessions are not eligible, `changeGateway` resets the counters, non-finite or out-of-range hitch ratios are ignored. `ScrollDiagnosticsTests`. Privacy copy is owned by the consent work and was not touched here. |
| 7 | High | Fixed in `8436cea` | No sleeps remain in the APNs pool workers; retries are deadlines in the durable queue (`defer_push`). `test_push.py`. |
| 8 | Medium | Fixed in `8436cea` | `ChatScroller.holdFirstRow` cancels the pending release and clears `navigationActive` before taking its anchor. |
| 9 | Medium | Partly fixed in `8436cea`, finished here | Shared parser `bridge_dashboard_auth.py` handles comments, indentation and quoting. Still wrong: the phone preferred any plain password over a `password_hash` (Hermes checks env password, else a hash, else config password), and YAML values that are not strings (`password: 2468`) were dropped. Fixed in `32bc7b1`; tests `test_password_precedence_matches_the_hermes_dashboard`, `test_yaml_scalars_that_are_not_strings_are_their_text`, and the corrected `test_hermes_env_file_wins_over_config_like_it_does_in_hermes`. |
| 10 | Medium | Fixed in `8436cea` | `_quiet_since` quiets only alerts with `asked_at is None`. `test_push_watch.py` covers an intervening background alert. |
| 11 | Medium | Fixed in `8436cea` | The local feed records per-device quiet decisions, unread state and journal entries; `local_events` returns `quiet`, and `ReplyNotifier` honors it. `test_push.py`. |
| 12 | Medium | Fixed in `8436cea` | `bridge_transcript` cleans the last text part of `content_parts` and keeps the media. `test_inline_media.test_final_marker_is_removed_from_inline_media_parts`. |
| 13 | Medium | Fixed in `8436cea` | `strip_trailing` drops the last line by index; Swift `Silence.isSilent` trims before the length cap and `visibleReply` runs before `Headline.of`. `test_silence.py`, Swift `ReplyDestinationTests`. |
| 14 | Medium | Fixed in `8436cea` | `clearDelivered` matches the visible root and thread, and runs again from `resolveVisible`; `willPresent` returns `[.list, .badge]` for passive alerts. `ReplyDestinationTests`. |
| 15 | Medium | Fixed in `8436cea` | Row geometry returns nil outside `.reading`; the eager split index is cached in `HeldEagerTail`. |
| 16 | Medium | Fixed in `8436cea` | `queue_state` counts waiters, cancels only with the last one, and raises a fresh `TurnError(503)` for outages and timeouts. `test_queue_read_timeout.py`. |
| 17 | Medium | Fixed in `8436cea` | `bridge_push_watch` uses `FINAL_REASONS` when retiring a pending turn. `test_push_watch.py` starts with `verification_required`. |
| 18 | Medium | Fixed in `8436cea` | `_root_map` accepts column-0 comments and maps `null`/`~` to empty; a non-map `model:` returns empty after a successful YAML load. `test_status.py`. |
| 19 | Medium | Fixed in `8436cea` | `HMKeyboardDismissTap` is a `UIViewRepresentable` that attaches to its own window and removes the recognizer on window change and in `dismantleUIView`. UI search tests. Physical iPad multiwindow is still unverified. |
| 20 | Medium | Fixed in `8436cea` | `API.AutoProjectFailure.noChats` maps `no_chats` on both the direct and job paths. `ReplyDestinationTests`. |
| 21 | Medium | Fixed in `8436cea` | `_read_body` caps `/m/diagnostics/scroll` at `bridge_diagnostics.MAX_BODY`, recent ids are an in-memory ring, `default_path` resolves the root state dir. `test_diagnostics.py`. |
| 22 | Low | Fixed in `8436cea` | `Tests/test_push.py` strips leading zero bytes before checking the high bit; an explicit `00 80` case covers it. |
| 23 | Low | Fixed in `8436cea` | Latest and Thinking respect Reduce Motion, `ThinkingStatus` is 44 pt, the dashboard has a reduced-motion guard, a 44 px summary and Escape/outside-click close. |
| 24 | Low | Fixed in `8436cea` | `ChatScroller.jump` cancels the release task and clears navigation state; `SnapToEnd` notes `.jump`. |
| 25 | Low | Fixed in `8436cea` | Settings binds `ScrollDiagnostics.shared` directly, `Report.merge` is gone, the test warning is gone. |
| 26 | Low | Fixed in `8436cea` | `run-ui.sh` defaults to `Tests/qa-sim.sh`, sets `HERMES_BUNDLE_ID`, no longer filters output; Chats search and Thinking scroll-hold tests exist. |
| 27 | Low | Fixed in `8436cea` (one part was not a bug) | `_guarded` catches `ConnectionAbortedError`; new token tables declare `updated REAL`. The `ResourceWarning` attribution to `Devices.active` was wrong: it already closes its connection with `contextlib.closing`. |

## Verification

Run on 2026-12-14 on frostbyte, with its own iOS 27.2 iPhone 18 Pro simulator, while other builds kept the load
average between 600 and 900. That load made several timing and OCR tests flaky.

- Baseline, unchanged `main` (`64ecf65`), full Python suite: 1044 tests, 4 failures, 2 errors, 2 skipped. Run on
  their own, five passed (media digest and native-first OCR, schedule queue). One failed every time:
  `test_runtime_warning.test_busy_pick_asks_viewers_at_claim_boundary`. Its mock predated Hermes's async store
  (`store.aio`). Fixed in `25b12cd`; it is test drift, not a bridge bug.
- Branch, full Python suite (`(cd Tests && "$PY" -m unittest discover -p 'test_*.py')`, Hermes venv, Python 3.14):
  1046 tests, 1 failure, 2 skipped. The failure was `test_fileworks` recipe "slides as images" on `p.pptx`; it
  passed when run alone (1 test, OK).
- `bash Tests/run-swift.sh "$UDID"`: exit 0, all 37 suites (35 host and the MediaImport and PixelSprites
  simulator suites).
- `bash Tests/UI/run-ui.sh "$UDID"`: 15 tests, 0 failures, including the new
  `testApprovalArrivingUnderAnotherSheetIsShown`.
- Fail-before checks: the two new dashboard login tests and the corrected precedence test failed on the old
  `bridge_dashboard_auth.py` (3 failures) and pass on the new one (`test_hardening`: 25 tests, OK). The new
  approval UI test failed on `main` ("the approval reaches the screen") and passes on the branch.
