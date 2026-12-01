# Prometheus

**An independent iPhone client for [Hermes Agent](https://github.com/NousResearch/hermes-agent).** Start a chat on your computer, then pick it up on your phone. Watch replies stream, approve actions, and send files without moving your Hermes installation.

[Download on the App Store](https://apps.apple.com/app/prometheus-fire-from-the-gods/id6838232599) · [Setup guide](docs/setup.md) · [Get help](https://github.com/afahmi1/hermes-mobile/issues) · [Privacy](PRIVACY.md)

## Try it without a computer

Install **Prometheus: Fire from the Gods** on an iPhone running iOS 17 or later. Tap **Explore a Sample** on the sign-in screen. It uses built-in chats, needs no account, and doesn’t connect to a gateway.

## Connect your own Hermes Agent

You need a Mac, Linux, or Windows computer running Hermes Agent, and [Tailscale](https://tailscale.com/download) on both the computer and your iPhone, signed into the same tailnet. Hermes keeps running on the computer. The phone connects privately through the Prometheus bridge; don't expose the bridge port to the public internet.

1. Start the Hermes gateway on your computer if it isn't already running. Use the [setup guide](docs/setup.md#steps) for the bridge install command for your OS.
2. Set up **Tailscale Serve** and run the bridge's `--doctor` check, as shown in the guide. Copy the HTTPS address it prints, including the port.
3. In Prometheus, paste that address. Use your Hermes dashboard login or generate a **Pairing code** on the computer. Pairing codes expire after five minutes. Don't paste them into a chat.
4. Open an existing chat or send a test message. The same chat should appear in Hermes on your computer.

**Having a setup assistant do it?** Give it [this setup guide](https://github.com/afahmi1/hermes-mobile/blob/main/docs/setup.md) and tell it which computer runs Hermes. Ask it to stop at the sign-in step so you can enter your credentials directly on your iPhone.

## What you can do from your phone

- Follow live replies, tool activity, and skill use in the same chats you use on desktop.
- Answer questions, approve actions, guide a running reply, or queue another message.
- Send photos, videos, and documents. Watch GIFs in chat or open media fullscreen.
- Switch models per chat, search your history, and branch from a saved message.

The published app connects to your bridge, not a Prometheus cloud account. Pairing-code sign-in doesn't grant owner access to Add-ons or device management. See [device access](docs/device-access.md) for those controls.

![Prometheus for iPhone showing a chat list, a reply, bots, and status](docs/screenshots/hero.png)

**Not connecting?** Run the [bridge check](docs/setup.md#steps) on the computer first. If it passes, check that Tailscale is on on your iPhone and that you entered the full HTTPS address with its port. For an existing installation, see [updating the bridge](docs/setup.md#after-updating-new-code-a-hermes-update-a-pulled-pr).

## What's in this repo?

`App/` is the iPhone app. `Bridge/` connects it to Hermes Agent. `Windows/` contains the Windows installers. `Status/` is the optional host dashboard.
