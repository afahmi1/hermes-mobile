# Transcript and composer (-HMOpenChat default/demo-thermocline, Draft, Live, Approval), 2026-12-03

Job: read what the bot did and answer it; when it asks permission, decide quickly and safely.

## Scores (before)
Hierarchy 4 · Spacing and rhythm 4 · Typography 4 · Color and contrast 4 · Fit with system 4 · States 3 · Accessibility 2 · Copy 4

## The read
The transcript itself is right: unboxed assistant copy, lead bubbles, mono tool summary and times, a quiet action row, the pinned bar. Leave it. The weak spots are the edges: the approval sheet opens with an empty band under "Approve?" and gives "Allow once" and "Allow for this chat" identical weight; at accessibility sizes its choices sit below the fold of a fixed half sheet. At the same sizes the composer's attach and commands glyphs collide, the placeholder is cut mid-letter, and the background task card truncates its title to two words.

## Keep
Message rhythm, bubble color and radius, mono tool row, action row, pinned bar, composer layout, stop and queue controls, model chip (the release thread owns it).

## Remove
The empty band above the approval request.

## Change
- Approval: compact sections; weight on the narrowest grant; full height at accessibility sizes.
- Composer glyphs capped at xxxLarge with the large content viewer; placeholder truncates with an ellipsis.
- Subagent card wraps and stacks at accessibility sizes; radius from the panel token.
- HMButtonStyle vertical padding (only visible at large text).

## Variants (stance: how much the sheet leans on the decision)
- A · tight list: native Form, no band, Allow once semibold. Bets on native rows and words. Costs little; still a list of three equal-looking rows to a casual eye.
- B · decision bar: choices pinned in a bar, Allow once filled, Deny beside it. Bets on the decision never scrolling away. Costs: a filled Allow nudges approving a git push; an empty gap at half height; buttons cramped at AXL.
- C · question: unboxed headline, command in a code well, three equal quiet buttons. Bets on reading first, no default. Costs: faint in light mode; button labels touched the edges at AXL (found the shared button padding bug).

## Picked
A, chosen in the design pass with Zayd away. Native, safe (no filled Allow), and it fixes the band. B is the strongest alternative if he wants the decision always visible; apply B.patch on the landed commit's parent.
