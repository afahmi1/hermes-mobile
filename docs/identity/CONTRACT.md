# Bot identity: About You, Memory, Personality

Goal (owner's words): "copy how easy it is to make changes to the about you, memory, and personality sections of
each bot" from the Moonstone app. The unit he acts on is ONE remembered fact, or the personality text. He should go
from a bot's page to a saved change in: tap card, tap fact, type, Save.

| Section     | key           | File (in the bot's profile home) | Shape             |
|-------------|---------------|----------------------------------|-------------------|
| About You   | `user`        | `memories/USER.md`               | list of entries   |
| Memory      | `memory`      | `memories/MEMORY.md`             | list of entries   |
| Personality | `personality` | `SOUL.md`                        | one Markdown text |

## HTTP (all owner only, through the existing `/m/manage` gate; `<bot>` is a profile id)
`/m/capabilities` gains feature `bot_identity_v1` and boolean `can_edit_identity` (= owner).

`GET /m/manage/bots/<bot>/identity` -> 200
```json
{"bot":"research",
 "user":   {"enabled":true,"exists":true,"revision":"<hex>","used":1025,"limit":1375,"external_provider":null,
            "entries":[{"id":"<hex>","text":"full entry text"}]},
 "memory": {"...same shape..."},
 "personality": {"exists":true,"revision":"<hex>","text":"...","used":9073,"limit":20000},
 "undo": {"user":false,"memory":true,"personality":false}}
```
- `used`/`limit` count characters the way Hermes does (entries joined by its delimiter). `id` is a hash of the whole
  entry text. `revision` is a hash of the file's text ("" file and missing file are defined and distinct through `exists`).
- `enabled` false means that bot's config turns the store off; entries still load and stay editable.

Writes. Each returns 200 with the full GET document, so the phone repaints from one answer:
- `POST   .../identity/<user|memory>/entries` `{"text"}` add
- `PUT    .../identity/<user|memory>/entries/<id>` `{"text"}` replace that exact entry
- `DELETE .../identity/<user|memory>/entries/<id>` remove that exact entry
- `PUT    .../identity/personality` `{"text","revision"}` replace; `revision` is the one the edit started from
- `POST   .../identity/<user|memory|personality>/undo` put back the version before the last change made from the
  phone; a second undo goes one further back. Refused with `conflict` when the file changed since (a bot saved something).

Errors use the bridge's `{"error":"plain sentence","code":"..."}`:
`owner_required` 403, `not_allowed` 403 (bot opted out), `not_found` 404 (unknown bot), `gone` 409 (that entry is no
longer there), `conflict` 409 (text changed since it was opened), `over_limit` 409 (plus `used`, `limit`, `over`
integers), `blocked` 422 (Hermes's safety scan refused the text), `empty` 400, `too_long` 413, `nothing_to_undo` 409,
`failed` 500. `gone`, `conflict` also carry `"identity"`: the current GET document.

## Rules
- Entry writes go through Hermes's own MemoryStore (its lock, scan, limits, atomic write), scoped to that bot's home.
  No second parser or writer for these files. SOUL.md is written atomically with its mode kept, symlink never replaced.
- Before every write the previous file text is kept, 0600, in a per-bot history under the bridge state folder, newest 20.
- Logs and errors never hold entry text, SOUL text or paths. Tests use fixture homes, never `~/.hermes`.
- When a change applies: a chat already open keeps the copy it started with; new chats use the saved version.

## Ownership
Bridge half: `Bridge/**`, `Tests/test_*.py`, `docs/identity/bridge.md`. App half: `App/**`, `Tests/*.swift`,
`Tests/run-swift.sh`, `Tests/UI/**`, `docs/identity/app.md`. Nobody edits this file, README, or the build number.
