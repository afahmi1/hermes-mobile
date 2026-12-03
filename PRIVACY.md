# Prometheus privacy policy

Last updated: December 3, 2026

Prometheus is an iPhone app for talking to Hermes Agent, software you run on your own computer. This policy explains what the app does with your information.

## The short version

- Prometheus uses a notification relay for gateways that enable it. It collects no analytics, advertising data or tracking data. Optional scroll diagnostics go to your own gateway.
- Your chats go to the Hermes gateway you sign in to, usually your own Mac or PC. The optional notification relay delivers encrypted previews.
- Your Hermes sends your messages to the model provider you chose in Hermes (for example a hosted or local model). That provider's own privacy policy covers what it does with them.

## What the app sends, and where

When you sign in to your gateway, Prometheus sends it:

- the messages you type, and any photos, files or videos you attach
- your choices in the app, such as which model or chat to use
- a device name and a sign-in token so the gateway knows it is your phone
- if you allow notifications, a push token so your gateway can tell you when a reply is ready, which chat you have open (so that chat doesn't notify), and which kinds of notification you want

Everything goes over an encrypted HTTPS connection to the address you enter. Prometheus asks you to agree to this before you first sign in.

Your Hermes gateway then decides what to send to model providers. That is set up in Hermes, on your computer, not in this app.

## Notification delivery

When your gateway uses the Prometheus relay, your phone registers its Apple push token and confirms a one-time challenge delivered by Apple. The relay runs on Cloudflare at `push.zayd.wtf`. It uses the token to address your phone and keeps an encrypted routing token, registration identifiers, delivery limits and short-lived delivery receipts. Cloudflare processes the phone’s and bridge’s IP addresses to limit requests. The gateway encrypts the notification preview and chat destination with your phone’s public key before sending them. The relay queues that ciphertext and can see delivery timing, size, urgency and whether Apple accepts it. The relay does not log notification payloads. Apple receives the ciphertext and a generic alert. Your phone decrypts the preview using a private key in its Keychain.

Signing out schedules revocation of that gateway’s send credential. If your phone is offline, the app retries when it next becomes active or learns the gateway’s capabilities. The relay removes registrations when Apple reports the device token is invalid. Gateways configured with their own Apple push key can send directly to Apple. In that mode Apple receives the preview in the push request.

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

"Explore a Sample" shows built-in example chats. In sample mode nothing you type leaves your iPhone, and the app supplies the sample replies.

## Permissions

- Camera: only when you take a photo or video, or scan a document, to attach to a message.
- Microphone: only when you record a voice message or a video to send.
- Photo library: only to send the video half of a Live Photo along with the photo. Photos you pick are otherwise shared with the app one at a time by iOS, without library access.
- Local network: to reach a gateway on your home network.
- Notifications: to tell you when a reply is ready, a run failed, a long task finished, or Hermes needs your approval or has a question. If you set up push notifications, your gateway sends them through Apple Push Notification service. Previews can include the chat title and the first line of a reply, error or question. iOS shows that text on a locked phone only if you allow notification previews there.

You can turn any of these off in iOS Settings.

## Children

Prometheus is not directed at children under 13 and does not knowingly collect their information.

## Contact

Questions or requests: open an issue at https://github.com/afahmi1/hermes-mobile/issues or email zaydkhan03@gmail.com.

Changes to this policy will be posted on this page with a new date.
