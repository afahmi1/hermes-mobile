# Bot identity in Prometheus

Open a bot from Bots, or tap its avatar in a chat header. The chat's model label still opens model settings. On owner phones with `bot_identity_v1` and `can_edit_identity`, the bot page shows About You, Memory, and Personality below New chat.

Tap About You or Memory, tap a fact, type, then Save. The plus button adds a fact. Swipe left to delete and use Undo to restore it. Search appears at seven facts. An off store can still be edited. Personality opens in a reader; tap the text or Edit for the full-screen editor. Save applies to new chats, not chats already open.

The app keeps the draft in the editor when a save fails. Cancel asks before discarding; swiping down can't close a dirty editor. If the bot changed the text, compare the current text with your draft. Use Theirs keeps the bot's version. Save Mine Anyway adds an entry as a new fact or retries the personality against the latest revision. Undo is per bot and section.

`BotIdentityStore` holds one bot's current document and serializes writes. Successful writes and conflict responses repaint from the document returned by the bridge. Entry IDs identify text, not a stable row across edits, so the conflict view shows new facts and lets you expand the complete list instead of guessing which fact replaced yours. Live counts estimate Python character counts and separator cost; the server's limits and overflow numbers win. Identity text and drafts are not put in the app's local chat cache.

## Offline QA

- `HM_SWIFT_SUITE=BotIdentity bash Tests/run-swift.sh` checks capability gating, request shapes, failures, counts and isolated demo writes.
- `bash Tests/UI/run-ui.sh "$UDID" -only-testing:HMUITests/BotIdentityUITests` checks the basic flow and the 15,000-character personality editor. It installs a demo app on the selected simulator and never contacts a bridge.
- `python3 Tests/UI/capture-identity.py "$UDID" /absolute/output/path` captures the eight screens in Light, Dark and Accessibility Medium. Size and appearance are launch arguments, so simulator settings stay untouched. `--mode` or `--conflict-only` narrows a rerun.

Demo Atlas has eight About You facts and two memories. Demo Research has its own About You fact and an empty, disabled memory. `-HMDemoIdentityConflict 1` simulates a bot change on the first edit of each section; `-HMDemoLongPersonality 1` gives Atlas a 15,000-character personality. These flags only affect the Debug demo.
