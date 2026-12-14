# Status (-HMTab 3), 2026-12-03

Job: is everything all right, and if not, what needs me?

## Scores (before)
Hierarchy 3 · Spacing and rhythm 4 · Typography 3 · Color and contrast 3 · Fit with system 2 · States 4 · Accessibility 2 · Copy 3

## The read
A dense, honest dashboard with good bones: one sentence on top, the heartbeat strip, then running work, jobs, incidents, runs, usage. Three things undercut it. The overview card leaked the system's grouped white (#FFFFFF, #1C1C1E in Dark) while every section below uses Thermocline surface-2 or surface-1, so the top of the page looked like another app. The headline says "needs a look" but its line listed running replies and bot counts before the failing job and incident that caused it. Metadata broke awkwardly: "2 / min. ago" across lines, raw model ids ("gpt-6.2-sol") where the inbox says "GPT 6.2 Sol", and unlabeled strip numbers ("9 sec", "386 ms").

## Keep
Headline sentence, heartbeat strip, lateral-line section headers, job and incident rows, provider usage, restart section.

## Remove
The unused tile grid (legacySummary, tile) and the unused short-model helper.

## Change
- Reasons first in the overview line.
- Mono counts (DESIGN.md), captions wrap at large text, counts top-aligned.
- Strip labels: "Last 8 sec", "Latest 14 ms"; misses use the danger token.
- Non-breaking relative times; ModelName.short in running rows.
- Running rows: no kind symbol at accessibility sizes (it overlapped the title), titles wrap.

## Variants (stance: how the overview stands apart)
- A · one surface: the overview is a row group like every section. Bets on calm consistency. Costs: the overview no longer pops; the headline has to carry it.
- B · glass: the overview is the one glass card. Bets on the overview as an object. Costs: barely distinguishable from surface-2 in Light (#E9E6DF vs #F5F1E7) and Dark (#191919 vs #151515), glass on a list row against DESIGN's "quiet solids rather than repeated glass".
- C · on the canvas: no card; sentence, strip and counts sit on the page. Bets on least chrome. Costs: hairlines float on the canvas, and in Dark the overview loses its grouping.

## Picked
A, chosen in the design pass with Zayd away. It removes the off-token white with the rule the rest of the page already follows. DESIGN.md's Status line now describes the summary card (it still described the retired tiles). Reverse: apply B.patch or C.patch on the landed commit's parent, or `git apply -R` the `.hmRows()` line.
