# Prometheus

The iPhone app for Hermes Agent (GitHub: `afahmi1/hermes-mobile`). SwiftUI app in `App/`, Mac bridge in `Bridge/`.

@AGENTS.md

- Look and feel: read `DESIGN.md` first, then `repo-notes/design/taste-log.md`. One loud thing per screen.
- Product limits: `PRODUCT.md`. Tests and the shared simulator: `docs/testing.md`.
- Other agents often work on this app from their own checkouts (`~/HermesMobile-wt/`). Before a build or a simulator run, check that `Prometheus QA` is free. Never touch the live bridge, `~/.hermes`, or a bot's personality or memory files from here.
- Try a screen without a real account: launch a Debug build with `-HMDemo 1 -HMTab N`. `DESIGN.md` lists the switches.
