# Prometheus privacy policy

Last updated: December 3, 2026

Prometheus is an iPhone app for talking to Hermes Agent, an AI agent you run on your own computer. This policy explains what the app does with your information.

## The short version

- Prometheus has no servers of its own. We collect no analytics, advertising data or tracking data. Optional scroll diagnostics go to your own gateway.
- The app talks only to the Hermes gateway you sign in to, usually your own Mac or PC.
- Your Hermes sends your messages to the AI model provider you chose in Hermes (for example Anthropic, OpenAI, DeepSeek or a local model). That provider's own privacy policy covers what it does with them.

## What the app sends, and where

When you sign in to your gateway, Prometheus sends it:

- the messages you type, and any photos, files or videos you attach
- your choices in the app, such as which model or chat to use
- a device name and a sign-in token so the gateway knows it is your phone
- if you allow notifications, a push token so your gateway can tell you when a reply is ready, which chat you have open (so that chat doesn't notify), and which kinds of notification you want

Everything goes over an encrypted HTTPS connection to the address you enter. Prometheus asks you to agree to this before you first sign in.

Your Hermes gateway then decides what to send to AI model providers. That is set up in Hermes, on your computer, not in this app.

## Scroll diagnostics

Scroll diagnostics are off by default in TestFlight and App Store builds. You can turn on “Share scroll diagnostics with your Mac” in Settings > Diagnostics. While sharing is on, leaving the foreground lets the app send a pending report to the signed-in gateway. Demo Mode collects and sends no scroll diagnostics. Turning sharing off, signing out or switching gateways discards any unsent measurements.

A report holds:

- how many chats you opened and how many times you scrolled one
- how often the app moved the list itself and why, how often the list jumped or lost your place, and by how many points
- the app version and build, the iPhone model family (for example iPhone17,1) and the iOS version
- iOS's own scroll-smoothness figure, when available
- a random id for the report itself, so one that is sent twice is counted once

It contains no messages, chat names or other content, and nothing that identifies you or your phone. Your gateway keeps each report with the time it arrived. Reports go only to your gateway, never to us or anyone else.

## What stays on your iPhone

Prometheus keeps a cached copy of recent chats, your drafts and messages waiting to send, so the app works smoothly and nothing you type is lost. Sign-in tokens are stored in the iOS Keychain. Cached chats are protected with iOS Data Protection and are excluded from backups. Signing out of a gateway removes its saved chats from the phone. Unsent drafts stay, so they come back when you sign in to that gateway again, and your gateway keeps a backup copy of each one; **Settings › Drafts** deletes them. Deleting the app removes everything on the phone.

## Sample mode

"Explore a Sample" shows built-in example chats. In sample mode nothing you type leaves your iPhone, and replies are written by the app, not by an AI.

## Permissions

- Camera: only when you take a photo or video, or scan a document, to attach to a message.
- Microphone: only when you record a voice message or a video to send.
- Photo library: only to send the video half of a Live Photo along with the photo. Photos you pick are otherwise shared with the app one at a time by iOS, without library access.
- Local network: to reach a gateway on your home network.
- Notifications: to tell you when a reply is ready, a run failed, a long task finished, or Hermes needs your approval or has a question. If you set up push notifications, your gateway sends them through Apple Push Notification service. Each one carries the chat's title and the first line of the reply, error or question, encrypted in transit to Apple and on to your iPhone. iOS shows that text on a locked phone only if you allow notification previews there.

You can turn any of these off in iOS Settings.

## Children

Prometheus is not directed at children under 13 and does not knowingly collect their information.

## Contact

Questions or requests: open an issue at https://github.com/afahmi1/hermes-mobile/issues or email zaydkhan03@gmail.com.

Changes to this policy will be posted on this page with a new date.
