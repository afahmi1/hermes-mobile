# Bot identity on the bridge

`GET /m/capabilities` advertises `bot_identity_v1` when the installed Hermes API fits. `can_edit_identity` is true only for an owner in that case. Without the required Hermes API, identity routes return 503 and other bridge routes keep working.

All identity routes start at `/m/manage/bots/<bot>/identity`. They require owner scope and a real, keyed profile that hasn't opted out. Health and journal profiles follow the same rule.

| Method and suffix | Body | Action |
|---|---|---|
| `GET` | none | Read all three sections |
| `POST /<user\|memory>/entries` | `text` | Add one fact |
| `PUT /<user\|memory>/entries/<id>` | `text` | Replace one exact fact |
| `DELETE /<user\|memory>/entries/<id>` | none | Remove one exact fact |
| `PUT /personality` | `text`, `revision` | Replace the Markdown |
| `POST /<section>/undo` | none | Undo the latest remaining phone edit in that section |

Each successful write returns the full identity document. Request bodies are capped at 4 MiB. The personality budget uses Hermes's configured `context_file_max_chars` when set, otherwise its no-model floor (20,000 characters). A particular chat model may allow more. The bridge refuses symlinked identity files instead of writing through them to another profile.

## History and manual recovery

Look in `$HERMES_MOBILE_STATE_DIR/identity/<bot>/history.json` (default state: `$HERMES_HOME/mobile`, whose default home is `~/.hermes`). The owner-only file (`0600`) keeps the newest 20 writes for that bot, including snapshots taken before undo. Each record has a section, exact `before.text` and `before.exists`, and the post-write `after.revision` and `after.exists`. The revision is SHA-256 of the exact UTF-8 text, including original line endings. A missing file and an empty one have the same text hash, but different `exists` values.

Use phone Undo first. To recover by hand, pause writers for that profile, check that the current file matches the record's `after` stamp, and make a private copy of the current file. Restore the decoded `before.text` as UTF-8, without adding a newline, to `memories/USER.md`, `memories/MEMORY.md`, or `SOUL.md` as appropriate. Keep the existing mode. If `before.exists` was false, restoring that state means removing the file after making the copy. Don't edit the journal; a manual recovery can leave the phone's remaining Undo out of sync. If the stamp doesn't match, compare the newer text and merge by hand rather than overwriting it.

## When does this reach a chat?

Saving changes the profile files immediately, not any chat's stored prompt. A fresh chat picks them up when Hermes builds its first prompt. A continuing chat normally reuses its old prompt on its next turn, even after reconnecting or restarting the bridge. Hermes initializes the built-in memory snapshot in `agent/agent_init.py:1136-1159`; `tools/memory_tool_store.py:657-660` returns that frozen snapshot. The prompt builder includes those blocks and reads the profile's SOUL.md in `agent/system_prompt.py:582-615`. It restores the saved prompt or builds a new one in `agent/conversation_loop.py:887-946`.

An already-open chat adopts the edits if Hermes later rebuilds its prompt. That includes a committed compaction (`agent/conversation_compression.py:2967-3005`, which reloads memory via `agent/system_prompt.py:886-904`) and an explicit `hermes sessions refresh-prompts` request on the chat's next turn (`agent/prompt_refresh.py:1-13,88-105,120-141`). Resume also rebuilds if the persisted prompt is missing or no longer matches the runtime (`agent/conversation_loop.py:853-855,921-946`). The phone save does not trigger any of these, and never changes an in-flight turn by itself.
