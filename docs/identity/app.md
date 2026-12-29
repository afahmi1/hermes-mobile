# Bot identity in Prometheus

Open a bot from Bots, or tap its face once in a chat to open its page as a sheet. Closing it returns to the same chat draft and typing position. The chat's model label still opens model settings. On owner phones with `bot_identity_v1` and `can_edit_identity`, About You, Memory and Personality sit directly under the bot header. The cards stack at accessibility text sizes.

Tap a card, tap an entry, type, then tap the checkmark. The editor starts at the end and shows room left. Plus adds an entry. Swipe left to delete, or long-press for Edit and Delete. Search appears at seven entries. Lists show their character use at the end. A disabled store can still be edited. A duplicate add says the entry is already there and does not create an Undo step.

Personality opens as formatted Markdown. Edit opens the full-screen source; heading styling changes no text. The checkmark saves. A short notice offers Undo after a write, and the section's actions menu keeps Undo available while history exists. New chats read the new text when they start. An open chat can pick it up later if Hermes rebuilds its prompt.

The app keeps the draft in the editor when a save fails. Cancel asks before discarding; swiping down can't close a dirty editor. If the bot changed the text, compare it with your draft. Use Theirs keeps the bot's version. Save Mine Anyway adds your entry or tries the personality against the latest revision. An incompatible Hermes version has its own message.

`BotIdentityStore` holds one bot's document and serializes writes. Replies and conflicts repaint from the bridge document. Entry IDs identify text, not stable rows, so the conflict view shows new facts and lets you expand the current list rather than guessing which row changed. Counts estimate the bridge's Unicode code points and separator cost; the server's overflow numbers win. Identity text and drafts are not stored in the local chat cache.

## Offline QA

- `HM_SWIFT_SUITE=BotIdentity bash Tests/run-swift.sh` checks capability gating, requests, failures, counts and demo writes.
- `bash Tests/UI/run-ui.sh "$UDID" -only-testing:HMUITests/BotIdentityUITests` checks the four-tap edit from chat, draft focus on return, the entry menu, Undo, duplicate handling and the 15,000-character personality editor. It installs a Debug demo app on the named simulator and never contacts a bridge.
- `python3 Tests/UI/capture-identity.py "$UDID" /absolute/output/path` captures the flow in Light, Dark and Accessibility Medium. Size and appearance use launch arguments, not simulator settings. `--mode` or `--conflict-only` narrows a rerun.

Demo Atlas has eight About You entries and two memories. Demo Research has its own About You entry and an empty, disabled memory. `-HMDemoIdentityConflict 1` simulates a bot change on the first edit of each section; `-HMDemoLongPersonality 1` gives Atlas a 15,000-character personality. These flags only affect the Debug demo.
