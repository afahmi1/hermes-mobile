# Prometheus privacy policy

Last updated: December 28, 2026

Prometheus is an iPhone app for talking to Hermes Agent, software you run on your own computer. This policy explains what the app does with your information.

## The short version

- Prometheus uses a notification relay for gateways that enable it. It collects no analytics, advertising data or tracking data. Scroll and voice diagnostics go to your own gateway when enabled.
- Your chats go to the Hermes gateway you sign in to, usually your own Mac or PC. The optional notification relay delivers encrypted previews.
- Your Hermes Agent sends your chats to the AI provider you chose in Hermes (for example Anthropic, OpenAI, Google or OpenRouter) so it can write replies. Before the first message goes to a provider, the app names that provider and asks your permission. See [AI providers](#ai-providers).

## What the app sends, and where

When you sign in to your gateway, Prometheus sends it:

- the messages you type, and any photos, files or videos you attach
- your choices in the app, such as which model or chat to use
- a device name and a sign-in token so the gateway knows it is your phone
- if you allow notifications, a push token so your gateway can tell you when a reply is ready, which chat you have open (so that chat doesn't notify), and which kinds of notification you want

Everything goes over an encrypted HTTPS connection to the address you enter. Prometheus asks you to agree to this before you first sign in.

## AI providers

Hermes Agent writes its replies with an outside AI service, called a model provider, that you choose and sign up for in Hermes on your computer. Prometheus never contacts a provider itself, but what you send in a chat reaches one through your Hermes, so the app treats it as sharing with that provider.

**What is shared:** the messages you write or dictate, the chat's earlier messages and replies, photos, videos, files and voice recordings you attach, project instructions and reference files you add, and anything your agent reads on your computer to answer, such as file contents or command output.

**How it is collected:** only from what you type, dictate, attach or share into a chat. Prometheus does not read anything else on your phone for this.

**Who receives it:** first your own Hermes Agent, then the provider that chat uses (and, if you set fallbacks in Hermes, a fallback provider when the first cannot answer). The app shows each provider's name.

**What it is used for:** only to write the reply to your chat, and to run the tools you ask your agent to use. Prometheus does not use it for advertising, analytics, training or anything else, and has no server that stores it.

**Your permission:** before anything from a chat is sent to a provider for the first time, Prometheus shows what is sent and who receives it, by name, and asks you to allow it. If a chat switches to a provider you have not allowed, it asks again. If you say no, nothing is sent and your message stays in the message box. You can withdraw permission in **Settings › Privacy**, and you will be asked again before the next message is sent.

**How providers protect it:** Prometheus has no agreement with any provider. You use a provider under your own account and its terms, which must protect your data at least as well as this policy; choose and allow only providers whose terms do. Policies for common providers: [Anthropic](https://www.anthropic.com/legal/privacy), [OpenAI](https://openai.com/policies/privacy-policy/), [Google](https://policies.google.com/privacy), [OpenRouter](https://openrouter.ai/privacy), [DeepSeek](https://cdn.deepseek.com/policies/en-US/deepseek-privacy-policy.html), [Nous Research](https://portal.nousresearch.com/privacy). A model that runs on your own computer, such as one served by Ollama or LM Studio, keeps your chats there.

## Voice conversations and wake phrase

Voice mode transcribes speech on your iPhone. Your computer receives the text so Hermes can reply. On supported connections, a pause can send a draft of your words to start preparing the reply before you finish talking. The provider permissions above apply to these words too. Your computer uses a speech service to read replies aloud. Voice notes and videos you choose to attach include the recorded audio.

If you turn on “Listen for a wake phrase” in Settings → Voice, the microphone can stay active in the background, including while your phone is locked. Your iPhone checks for the phrase locally. Teaching it your voice saves text variants on your phone, not recordings. Changing the phrase clears those variants. When the phrase is recognized, voice mode starts in your chosen chat. Turn the switch off to stop listening for the phrase. You can revoke microphone access in iOS Settings.

“Share voice diagnostics with your Mac” is on by default in Settings → Voice. Your own bridge receives playback and wake detection statistics, audio route information, timing and errors to help diagnose problems. Reports exclude recordings and transcripts. Turn off sharing to stop future reports. You control the diagnostic files on your computer and can delete them there.

## Notification delivery

When your gateway uses the Prometheus relay, your phone registers its Apple push token and confirms a one-time challenge delivered by Apple. The relay runs on Cloudflare at `push.zayd.wtf`. It uses the token to address your phone and keeps an encrypted routing token, registration identifiers, delivery limits and short-lived delivery receipts. Cloudflare processes the phone’s and bridge’s IP addresses to limit requests. The gateway encrypts the notification preview and chat destination with your phone’s public key before sending them. The relay queues that ciphertext and can see delivery timing, size, urgency and whether Apple accepts it. The relay does not log notification payloads. Apple receives the ciphertext and a generic alert. Your phone decrypts the preview using a private key in its Keychain.

Signing out schedules revocation of that gateway’s send credential. If your phone is offline, the app retries when it next becomes active or learns the gateway’s capabilities. The relay removes registrations when Apple reports the device token is invalid. Gateways configured with their own Apple push key can send directly to Apple. In that mode Apple receives the preview in the push request.

## Scroll diagnostics

Scroll diagnostics are off by default in TestFlight and App Store builds. You can turn on “Share scroll diagnostics with your Mac” in Settings > Diagnostics. While sharing is on, leaving the foreground lets the app send a pending report to the signed-in gateway. Demo Mode collects and sends no scroll diagnostics. Turning sharing off, signing out or switching gateways discards any unsent measurements.

A report holds:

- how many chats you opened and how many times you scrolled one
- how often the app moved the list itself and why, how often the list jumped or lost your place, and the size of layout changes that kept a row in place
- the app version and build, the iPhone model family (for example iPhone17,1) and the iOS version
- iOS's own scroll-smoothness figure, when available
- a random id for the report itself, so one that is sent twice is counted once

It contains no messages, chat names or other content, and nothing that identifies you or your phone. Your gateway keeps each report with the time it arrived. Reports go only to your gateway, never to us or anyone else.

## What stays on your iPhone

Prometheus keeps a cached copy of recent chats, your drafts and messages waiting to send, so the app works smoothly and nothing you type is lost. Sign-in tokens are stored in the iOS Keychain. Cached chats are protected with iOS Data Protection and are excluded from backups. Signing out of a gateway removes its saved chats from the phone. Unsent drafts stay, so they come back when you sign in to that gateway again, and your gateway keeps a backup copy of each one; **Settings › Drafts** deletes them. Deleting the app removes everything on the phone.

## Sample mode

"Explore a Sample" shows built-in example chats. In sample mode nothing you type leaves your iPhone, and the app supplies the sample replies. Sample mode still shows the AI permission question so you can see it, and an answer there never applies to a real gateway.

## Permissions

- Camera: only when you take a photo or video, or scan a document, to attach to a message.
- Microphone: voice notes, videos, voice conversations, audio tests and optional wake phrase setup and listening.
- Photo library: only to send the video half of a Live Photo along with the photo. Photos you pick are otherwise shared with the app one at a time by iOS, without library access.
- Local network: to reach a gateway on your home network.
- Notifications: to tell you when a reply is ready, a run failed, a long task finished, or Hermes needs your approval or has a question. If you set up push notifications, your gateway sends them through Apple Push Notification service. Previews can include the chat title and the first line of a reply, error or question. iOS shows that text on a locked phone only if you allow notification previews there.

You can turn any of these off in iOS Settings.

## Children

Prometheus is not directed at children under 13 and does not knowingly collect their information.

## Contact

Questions or requests: open an issue at https://github.com/afahmi1/hermes-mobile/issues or email zaydkhan03@gmail.com.

Changes to this policy will be posted on this page with a new date.
