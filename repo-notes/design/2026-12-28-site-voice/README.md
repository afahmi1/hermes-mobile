# The site's voice, December 28, 2026

The idea: one loud thing per screen, everything else quieter. The rules are in `DESIGN.md`, the decisions in `../taste-log.md`.

- `prometheus-before-after-dark.png`, `prometheus-before-after-light.png`: Sample Mode on an iPhone 18 Pro simulator, iOS 27.2. PNGs here stay on disk and out of git.
- Checked in Thermocline Light and Dark, Classic Light (compared pixel by pixel with `main`: only the clock differs) and accessibility extra-large text.
- To see it: a Debug build with `-HMDemo 1 -HMTab 3`.

## After the bot-identity branch lands

`BotsView.swift` was being changed elsewhere that day. Once it is merged:

- `BotDetailView` and the new fact and personality pages: `.hmCanvas(tabEdge: .always)` and `.hmPageTitle()`, so a bot's own name is not set in the display face.
- The new identity cards use tinted icon tiles, which Settings and Add-ons just lost. Drop them in Thermocline or note the exception in `DESIGN.md`.
