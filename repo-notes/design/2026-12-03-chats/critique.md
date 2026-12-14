# Chats list (-HMTab 0), 2026-12-03

Job: find the chat I want to continue, and see which ones need me.

## Scores (before)
Hierarchy 4 · Spacing and rhythm 4 · Typography 3 · Color and contrast 4 · Fit with system 3 · States 3 · Accessibility 2 · Copy 4

## The read
A calm, well-ordered inbox. Titles lead, previews are quiet, mono details sit last, and the chips are clear. The cracks are in the structure words: the day labels ("Pinned", "Today") are the only section labels in the app that are not the mono system label, and the pinned chat says "Pinned" twice, once above it and once inside it. At the largest text size the pinned chat's title was cut to one line with an ellipsis.

## Keep
Search field, chip row and its lead tint, row order (title, preview, mono meta), no chevrons, quiet initials, empty state with the Horizon-eye, the no-results copy.

## Remove
- The "Pinned" label on a row that already sits under the Pinned label (Rams: a label that repeats the section).
- The stray hairline under the empty, failed and no-results states.

## Change
- Day labels to the mono uppercase section label (DESIGN.md: section headers are 11 pt mono, 1.3 tracking, text-3). Classic keeps its footnote label.
- Pinned title at accessibility sizes: `.fixedSize(vertical: true)` so the List gives it its full height. (Hot reload swapped the code but the List kept the old row height; only a relaunch showed the fix.)
- Inline error over cached rows: "Try again" was text-2 body text with no border (Norman: not identifiable as a control). Now the quiet bordered button the full-screen failure state already uses.

## Variants (stance: how the row carries pin state)
- A · labeled: section says Pinned; the row keeps only the pinned-messages line. Bets on words and the section structure. Costs one line on pinned rows.
- B · one line: pin facts become words in the mono meta line, no icon row. Bets on density. Costs: at AXL "2 pinned messages" wraps as a loud mono phrase; search rows read "Pinned · 2 pinned messages".
- C · mark: pin glyph and count trail the meta line. Bets on iconography. Costs: at AXL the glyph lands mid-sentence in the wrapped meta (predicted, confirmed); a bare "2" needs VoiceOver words to mean anything.

## Picked
A, chosen in the design pass with Zayd away. Smallest change that removes the repetition and keeps words. Reverse: `git apply -R` the A part (see landed.patch) or apply B.patch / C.patch on the landed commit's parent.
