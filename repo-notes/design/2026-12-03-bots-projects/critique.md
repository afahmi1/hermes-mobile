# Bots (-HMTab 1) and Projects (-HMTab 2), 2026-12-03

Jobs: Bots, find the bot I want and see whether it can answer. Projects, find a project and see what Hermes changed in it.

## Scores (before)
Bots: Hierarchy 4 · Spacing 4 · Typography 3 · Color 4 · System 3 · States 4 · Accessibility 2 · Copy 3
Projects: Hierarchy 4 · Spacing 4 · Typography 4 · Color 4 · System 4 · States 4 · Accessibility 2 · Copy 4

## The read
Both are clean grouped lists with honest rows. Bots carries two mono lines per bot: a raw config id ("claude-opus-5-5 · anthropic") that the inbox and Status already translate, and a skill list cut off after two and a half names, which says less than a count would. Projects is right at standard size. At accessibility sizes both fall apart: Bots ends descriptions at "Quick answer…" beside a 44 pt avatar, and Projects cuts its marker to "Spot…" and clipped the summary's last line at the row's bottom edge.

## Keep
Row order, avatars at standard sizes, Front door tag, unreachable warning, project markers, search.

## Change
- Bots: friendly model and provider; avatars step aside at accessibility sizes; wrap descriptions and details.
- Projects: marker under the title (words only) at accessibility sizes; wrap the summary; fixedSize so the List gives the row its full height.

## Variants (Bots, stance: what the row says about a bot)
- A · names: friendly model and provider, skill names kept. Costs: still "thermocline, hermes-mobile, swar…".
- B · counts: one line, "Opus 5.5 · Anthropic · 6 skills". Costs: the names move to the bot's page; a long model and provider wraps "1 skill" to a second line.
- C · purpose: description and friendly model only. Costs: no hint of what the bot has been taught.

## Picked
B, chosen in the design pass with Zayd away. Same information density as before without a truncated list. Projects had no taste question; fixes only. Reverse: apply A.patch or C.patch on the landed commit's parent.
