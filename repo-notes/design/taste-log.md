# Prometheus taste log

Decisions from design reviews (app-design-review skill). Newest first. Read before proposing variants.

## 2026-12-03 · Context breakdown (chat sheet and Status rows)
- Job: see what is filling a chat's context, and free room if it is too full.
- Variants (disclosure): A inline (every category as a row in the Model & Effort sheet, biggest items, Compact) · B drill-in (one summary row in the sheet: headline, stacked finch bar, "Mostly tool results · 57%"; tap for a Context page with meanings, biggest items, Compact) · C dense inline (two-column legend, top three items, Compact, all in the sheet).
- Landed: B, chosen in the design pass while Zayd was away. Variant files in 2026-12-03-context-breakdown/variants/.
- Why: the sheet's job is model and effort. A was about 1,400 pt tall and pushed Effort and Model off screen; C was shorter but cramped and still in the way, and its legend truncated at large text. B keeps the sheet's controls in view and gives the breakdown a page of its own.
- Rules set: legend percentages are shares of what is in use (they add to 100); the bar is drawn against the whole window so free space shows. Overhead categories are neutral (silver steps, wing), the conversation takes the series colors, gold only on tool results. Status rows use warm cheek from 80%, never gold (provider usage owns the spark).
- Found on the way: the Status bar's loading task never ran (attached to an empty view); long meanings pushed numbers onto their own line; "/compress" wrapped at the slash in the confirmation. All fixed.
- Zayd's verdict: pending.

## 2026-12-03 · Sign-in, first run, model switch
- Sign-in and first run: right as designed; no change.
- Model switch (release 89): native alert with the cost in words, one quiet "after this reply" line; right as built, no change.
- Context breakdown: not on main yet; review when it lands.
- Zayd's verdict: pending.

## 2026-12-03 · Bots and Projects
- Jobs: find the bot I want and whether it answers; find a project and what Hermes changed.
- Bots variants (what a row says): A names (friendly model, skill names) · B counts ("Opus 5.5 · Anthropic · 6 skills") · C purpose (description and model only).
- Landed: B, chosen in the design pass while Zayd was away. Patches in 2026-12-03-bots-projects/.
- Why: a skill list cut after two and a half names says less than a count; raw ids disagreed with the inbox and Status.
- Projects: right as designed; large-text fixes only (marker cut to "Spot…", clipped summary).
- Zayd's verdict: pending.

## 2026-12-03 · Settings and Appearance
- Job: change how the app looks and behaves, and see which Mac this phone talks to.
- No variants: the screen is right. Kept the App Review link order (build 64 decision).
- Fixed: gateway state was color only (now words and VoiceOver), its line broke at large text, the Black / Ash picker had no visible label.
- Zayd's verdict: pending.

## 2026-12-03 · Status
- Job: is everything all right, and if not, what needs me?
- Variants (overview card): A one surface (row group like the rest) · B glass (the one glass card) · C on the canvas (no card).
- Landed: A, chosen in the design pass while Zayd was away. Patches in 2026-12-03-status/.
- Why: the overview leaked system white; A uses the rule every other section follows. B was nearly invisible against surface-2; C left hairlines floating.
- Also: line opens with what needs a look; mono counts; labeled strip; times keep their units; inbox-style model names; dead tile grid removed; DESIGN.md Status rule updated.
- Zayd's verdict: pending.

## 2026-12-03 · Transcript and approval sheet
- Job: read what the bot did and answer it; when it asks permission, decide quickly and safely.
- Variants (approval sheet emphasis): A tight list (native rows, Allow once semibold) · B decision bar (filled Allow once pinned at the bottom) · C question (unboxed request, equal quiet buttons).
- Landed: A, chosen in the design pass while Zayd was away. Patches in 2026-12-03-transcript/.
- Why: the transcript was already right; the sheet had a dead band and equal-weight grants. A fixes both without a filled Allow nudging approval of risky commands.
- Found on the way: approval choices hidden at accessibility sizes, composer glyphs colliding, placeholder cut mid-letter, task card titles cut to two words, button labels touching edges at large text. All fixed.
- Zayd's verdict: pending.

## 2026-12-03 · Chats list
- Job: find the chat I want to continue, and see which ones need me.
- Variants (pin state on the row): A labeled (section says Pinned, row keeps pinned messages) · B one line (pin facts as words in the mono meta) · C mark (pin glyph and count in the meta).
- Landed: A, chosen in the design pass while Zayd was away (he said to keep going). Patches in 2026-12-03-chats/.
- Why: the pinned row said Pinned twice. A removes the repeat and keeps words; B got loud at large text; C broke reading order at large text.
- Rule followed, not taste: day labels became the mono section label DESIGN.md already asks for.
- Found on the way: pinned title cut to one line at accessibility sizes; text-only retry on the inline error; stray separators under empty states. All fixed.
- Zayd's verdict: pending.

## 2026-12-03 · Connection popover (gateway battery)
- Job: tell me at a glance whether my computer is reachable and how long it will last.
- Variants: A gauge (battery card: mono level, state, track, health label) · B quiet rows (label/value grid) · C one line (battery chip in the header).
- Landed: A, chosen by Delilah while Zayd was away (he said to keep going). Reverse with the saved patches in 2026-12-03-connection-popover/.
- Why: the battery was six equal text lines; A makes the level the first thing seen and keeps the rest quiet. B truncated the state and address at popover width. C was the lightest but hid health in a sentence.
- Found on the way: at the largest text size the action labels broke inside words; actions and the level row now stack.
- Zayd's verdict: pending.
