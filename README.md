<p align="center">
  <img src="docs/screenshots/hero.png" alt="Prometheus on iPhone: the chat list, a live reply with a table, an approval, the Status tab and the light theme" width="100%">
</p>

<h1 align="center">Prometheus</h1>

<p align="center">
  <b>Your <a href="https://github.com/NousResearch/hermes-agent">Hermes Agent</a>, in your pocket.</b><br>
  A native iPhone app for every chat, bot and scheduled run on your own computer.<br>
  On the App Store as <b>Prometheus: Fire from the Gods</b>.
</p>

<p align="center">
  <a href="https://apps.apple.com/app/prometheus-fire-from-the-gods/id6838232599"><img src="https://img.shields.io/itunes/v/6838232599?style=for-the-badge&logo=apple&logoColor=white&label=App%20Store&color=000000" alt="Prometheus on the App Store"></a>
  <img src="https://img.shields.io/badge/iOS-17%2B-000000?style=for-the-badge&logo=apple&logoColor=white" alt="iOS 17 or later">
  <img src="https://img.shields.io/badge/SwiftUI-native-F05138?style=for-the-badge&logo=swift&logoColor=white" alt="Native SwiftUI">
  <br>
  <a href="https://github.com/NousResearch/hermes-agent"><img src="https://img.shields.io/badge/Hermes%20Agent-0.23.x-FFD700?style=for-the-badge" alt="Hermes Agent 0.23.x"></a>
  <img src="https://img.shields.io/badge/bridge-macOS%20%7C%20Linux%20%7C%20Windows-30363d?style=for-the-badge" alt="Bridge runs on macOS, Linux and Windows">
  <img src="https://img.shields.io/badge/network-Tailscale%20only-242424?style=for-the-badge&logo=tailscale&logoColor=white" alt="Reachable over Tailscale only">
  <a href="https://github.com/afahmi1/hermes-mobile/commits/main"><img src="https://img.shields.io/github/last-commit/afahmi1/hermes-mobile?style=for-the-badge&color=186377" alt="Last commit"></a>
</p>

<p align="center">
  <a href="https://apps.apple.com/app/prometheus-fire-from-the-gods/id6838232599"><b>Download</b></a> ·
  <a href="#quick-start"><b>Quick start</b></a> ·
  <a href="#a-tour"><b>Tour</b></a> ·
  <a href="#tips-and-hidden-tricks"><b>Tips and tricks</b></a> ·
  <a href="docs/setup.md"><b>Setup guide</b></a> ·
  <a href="https://github.com/afahmi1/hermes-mobile/issues"><b>Get help</b></a>
</p>

Start something on your computer, put your phone in your pocket, and pick it up from anywhere. Prometheus shows the
same chats the Hermes desktop app does (desktop, Telegram, the terminal, scheduled jobs), streams each reply live with
every tool step, and lets you approve, steer or queue the next message from wherever you are.

You don't need a Prometheus account. The app talks to a small bridge on **your** computer over your private
Tailscale network, and every chat stays in Hermes's own database.

> [!TIP]
> **Just looking?** Install the app and tap **Explore a Sample** on the first screen. Every tab works on built-in
> sample chats, with no computer, no account, and nothing leaving your phone.

## Contents

[Quick start](#quick-start) · [A tour](#a-tour) · [Tips and hidden tricks](#tips-and-hidden-tricks) ·
[How it works](#how-it-works) · [Privacy and security](#privacy-and-security) · [Requirements](#requirements) ·
[Setup in detail](#setup-in-detail) · [Troubleshooting](#troubleshooting) · [Contributing](#contributing) ·
[Credits and license](#credits-and-license)

## Quick start

You need Hermes Agent running on a Mac, Linux or Windows computer, and [Tailscale](https://tailscale.com/download) on that
computer and your iPhone, signed in to the same tailnet. Then it's four steps.

**1. Install the bridge** on the computer that runs Hermes:

```bash
git clone https://github.com/afahmi1/hermes-mobile.git
cd hermes-mobile
Bridge/install.sh                     # macOS or Linux
```

```powershell
powershell -ExecutionPolicy Bypass -File Windows\Install-HermesMobile.ps1   # Windows
```

**2. Share it on your tailnet.** This is tailnet-only HTTPS; nothing is exposed to the internet.

```bash
tailscale serve --bg --https=10001 http://127.0.0.1:9131
```

**3. Check everything.** The doctor prints one ✓/!/✗ line per check, the exact fix for anything missing, and the
address to type on your phone:

```bash
Bridge/run-bridge.sh --doctor         # Windows: Windows\Start-HermesMobile.ps1 -Service Bridge --doctor
```

**4. Sign in on your iPhone.** Open Prometheus, enter the address the doctor printed
(`https://<computer>.<tailnet>.ts.net:10001`), and sign in with your Hermes dashboard login or a single-use
**Pairing code** (`Bridge/run-bridge.sh --pair-code`, valid for five minutes). Your chats appear, and new ones you
start on the phone show up in the desktop app's Recents.

> [!NOTE]
> **Letting your agent set it up?** Point it at [docs/setup.md](docs/setup.md): ordered steps for macOS, Linux and
> Windows, each with a check. Ask it to stop before sign-in so you type your password or pairing code on the phone
> yourself, never into a chat.

## A tour

### Pick up any conversation

<img src="docs/screenshots/chats.png" align="right" width="230" alt="The chat list with filter chips, a pinned chat and today's chats">

- **One list for everything.** Chats from the desktop app, the phone, Telegram, the terminal and other clients, with
  the bot, model and source under each title. Filter chips narrow it: **Inbox** (everything you can continue),
  **Apps** (Hermes's own apps), **Telegram**, **Everything** (adds scheduled, subagent and tool runs) and **Archived**.
- **Several computers.** Add a laptop and a desktop side by side, each with its own sign-in. Switching a gateway
  switches chats, status and cached history together.
- **Fast, even when huge.** Chats open on the newest message, scroll at 120 Hz on ProMotion iPhones, and stay quick
  with thousands of messages and very long drafts.
- **Search everything.** Search chat titles and messages from the list, or tap **Search in chat** to search a
  chat's whole stored history and jump between matches.

<br clear="right">

### Watch it work, live

<img src="docs/screenshots/live-reply.png" align="right" width="230" alt="A reply streaming with a table, a running command and a background task">

- **Every step, as it happens.** Replies stream with each tool call, its duration, the skills Hermes loaded, and a
  card for every subagent showing its goal, model and steps. Tap a subagent to follow what it's doing.
- **Work started elsewhere shows up too.** A reply running on the desktop, in Telegram or as a subagent streams to
  the phone while it works.
- **Nothing lost to a bad signal.** Leave the app, lose signal or let the phone lock: the chat catches up when you're
  back, without duplicates.
- **Background tasks are visible.** "Working in the background" cards show what Hermes kicked off and how long it has
  been running; the chat says when it will resume.
- **On the Lock Screen.** A running turn shows as a Live Activity with its current step and elapsed time; approve or
  deny a command from there after unlocking. A widget shows your gateway and recent chats, and Siri and Shortcuts can
  start a message or check Hermes. [Live Activity, widget and Shortcuts](docs/system-surfaces.md)

<br clear="right">

### Stay in command

<img src="docs/screenshots/approval.png" align="right" width="230" alt="An approval sheet for a git push with Allow once, Allow for this chat and Deny">

- **Approve in one tap.** When Hermes wants to run something risky you see the exact command, then choose
  **Allow once**, **Allow for this chat** or **Deny**. Questions Hermes asks you appear the same way.
- **Guide or queue.** While a reply runs, Send becomes Queue: your next message waits for this reply to finish. Touch
  and hold it to **Guide this reply now** instead, steering the turn in progress.
- **Send later.** Touch and hold Send for **Send at…** a time you choose, or **Send at next reset** when a plan's limit
  refills. Your computer holds the message, so the phone can be closed.
- **Messages are never lost or doubled.** Each message is saved on the phone first and keeps one ID across retries.
  If the computer can't be reached it says "Saved on this phone" and sends when the connection is back.
  [How delivery works](docs/delivery.md)
- **Retry when limits reset.** A reply that failed on a rate limit offers **Try again** now or when the limit resets.

<br clear="right">

### Send anything, whole

<img src="docs/screenshots/voice.png" align="right" width="230" alt="The voice recorder sheet over a chat">

The composer's **+** menu takes **Photo or video**, **Take photo or video**, **Choose file or folder**, **Scan
document** and **Record voice**. You can also paste any copied file, photo, PDF or video, or drag things onto a chat
from Files, Photos or Safari.

- **Originals, not copies.** iPhone photos arrive as the original HEIC at full size (plus a JPEG copy for models that
  can't read HEIC), Live Photos send whole, and any file type goes up to 2 GB in resumable, verified chunks that keep
  uploading after you leave the app.
- **Folders and packages** (including Pages, Keynote and Numbers files) are zipped on the phone and attached as one.
- **Scans** become a multi-page PDF. **Voice messages** are recorded right in the chat.
- **Videos get watched.** For video and audio, the bridge builds a digest on your computer: a transcript with word
  timings, scene key frames, on-screen text, contact sheets and a small watch copy, so a model that can't read video
  still knows what's in it. [How media works](docs/universal-media.md)
- **Share from any app.** Use the iOS share sheet to send photos, files, links or text into a recent chat or a new
  chat with any bot, with an optional message.

<br clear="right">

### Replies made for a phone

<img src="docs/screenshots/chat-light.png" align="right" width="230" alt="A reply in the light theme with a table and Copy table">

- **Full Markdown.** Tables (with **Copy table**), callouts, checklists, and code blocks with **Copy** and **Wrap**.
  Tap `inline code` to copy it.
- **Media where Hermes put it.** A file path or `MEDIA:` tag in a reply turns into the picture right under that line.
  GIFs animate with a pause button beside them, videos play inline and go fullscreen without restarting, and
  documents, audio and 3D models open in Quick Look.
- **Pins.** Pin any message; the pinned bar at the top cycles through them like Telegram's. Pins live on your
  computer, so every device sees the same ones.
- **Long-press any message** for Copy, Copy as Markdown, Select Text, Reply with Quote, Edit as New Message, Pin and
  **Branch from Here**, which makes a real Hermes child chat that nests under the original on the desktop.

<br clear="right">

### Models, effort and cost, honestly

<img src="docs/screenshots/fallback.png" align="right" width="230" alt="The chat header saying Grok 4.7 answered, Opus 5.5 next">

- **Per-chat model and effort.** Tap the header, or type `/model` and `/effort`. The desktop sees the same setting.
- **Switch during a reply.** The header shows the current model. A line above the message box names the model waiting to take over. If Hermes needs
  permission, confirm on your phone. A message waiting for that decision stays with the chat.
- **Large chats.** Switching can make the next reply read the whole chat again at the new model’s input price.
  Under **Settings → Model switching**, Smart uses a $0.50 limit that you can adjust. It asks when the price is
  unknown or the estimate reaches the limit. Cost and data-sharing warnings always ask.
- **Who really answered.** When a fallback model replies, the header says so (*Grok 4.7 answered · Opus 5.5 next*),
  and the chat list shows the model that wrote the last reply.
- **Fallback chains you can read.** Each bot's fallbacks in order, tagged **Sub**, **Free** or **Paid per use**, so you
  can see whether a subscription running out would fall back to a paid API key.
- **What you paid.** Cost per model, split into what you paid and what a subscription covered, plus provider usage
  with weekly limits and reset times on the Status tab.
- **What fills the context.** Tap the header, then **Context**: how full the chat's context window is (Hermes's own
  measurement), a bar split into instructions, tool definitions, skills, memory, your messages, replies, thinking,
  tool results, attachments and earlier summaries, and the five biggest single items (*terminal output, 41k*).
  **Compact chat** summarizes earlier turns to free room, the same as `/compress`. The split is an estimate scaled to
  the measured total.

<br clear="right">

### Know what's running

<img src="docs/screenshots/status.png" align="right" width="230" alt="The Status tab with a summary, heartbeat strip and running work">

- **Status at a glance.** A summary of what needs attention, a heartbeat strip built from the app's own health
  checks, what's running now (chats, subagents and cron runs, each with its model, and a bar for how full each chat's
  context is), and what changed recently. A `hermes chat` run started from a terminal or a script is titled by its
  task. When your computer can't tell which chat a row belongs to, the row leaves the model out instead of guessing.
- **Scheduled jobs.** Every cron job, filterable by Active, Paused or Failing, with recent runs, incidents and the
  tokens cron used in the last day.
- **Provider usage.** Each account's limits as a bar with the exact percentage and when it resets.
- **Your computer's battery.** Tap the connection dot to see the gateway computer's battery level, charging state,
  Low Power Mode, health and cycle count (macOS and Windows).
- **Restart from the phone.** Restart Hermes now or when replies finish, or restart just the phone connection
  (owner sign-in).

<br clear="right">

### Notifications

Prometheus can alert you when a reply is ready, a turn fails, a long task finishes, or Hermes needs an approval or an
answer, wherever the work started: the phone, the desktop app, the terminal or a cron job. Choose which kinds you want
in **Settings → Notifications**. The chat you're reading never notifies, a quick follow-up in the same chat arrives
quietly, and approvals and questions are time-sensitive so they can break through Focus. Long-press a notification
to **reply right from it**.

Allow notifications on your iPhone and the App Store app can receive alerts even when the app is closed. Your bridge encrypts
each preview for your phone and sends it through the hosted relay. [Notification setup](#notifications-1)

### Bots, projects and add-ons

<table>
<tr>
<td align="center" width="33%"><img src="docs/screenshots/bots.png" width="220" alt="The Bots tab"><br><sub>Bots and their models</sub></td>
<td align="center" width="33%"><img src="docs/screenshots/projects.png" width="220" alt="The Projects tab"><br><sub>Projects, some spotted by Hermes</sub></td>
<td align="center" width="33%"><img src="docs/screenshots/addons.png" width="220" alt="The Add-ons screen"><br><sub>Skills, plugins and MCP servers</sub></td>
</tr>
</table>

- **Bots.** Every Hermes profile with its model, provider and skills. Start a chat with one, **Teach a skill** by
  describing it in plain words, or add a bot (owner sign-in).
- **Projects.** Hermes's own projects with their chats from every client, and **New chat in &lt;folder&gt;** to start one
  in a project's folder. Make any chat a project in one tap. Hermes also notices topics you keep coming back to and
  drafts a project for them (title, rules, instructions and a `Context.md`), which you keep or dismiss.
- **Add-ons.** Browse and install skills from the Skills Hub, plugins and MCP servers. Hermes scans every skill and
  shows what a plugin or server can reach before you approve it. Owner sign-in only:
  see [owner mode](docs/setup.md#owner-mode-add-ons-devices-restart).

### Make it yours

<table>
<tr>
<td align="center" width="33%"><img src="docs/screenshots/settings.png" width="220" alt="Appearance settings with mode, canvas and accent swatches"><br><sub>Mode, canvas and eight accents</sub></td>
<td align="center" width="33%"><img src="docs/screenshots/sprites.png" width="220" alt="Sprite and thinking-line settings"><br><sub>Sprites and thinking lines</sub></td>
<td align="center" width="33%"><img src="docs/screenshots/chats-light.png" width="220" alt="The chat list in the light theme"><br><sub>Thermocline, light</sub></td>
</tr>
</table>

- **Thermocline** is the default theme: warm stone paper in Light and true OLED black (or softer Ash) in Dark, with
  eight accents: Crown, Wing, Gold, Cheek, Chestnut, Plum, Green and **Silver**, which is brushed metal that catches
  the light as you tilt the phone. **Classic** keeps the original look, including a Liquid Glass option on iOS 26.
- **Sprites** show Hermes working: Live orbs, Dot matrix, Pixel flame, Terminal, Color orb, or pixel animals (a
  swimming Salmon, a flapping Macaw, a Trout). Subagents get their own companion sprite.
- **Thinking lines** are Playful by default, rotating through about a hundred small, strange lines ("the void has
  good posture") while Hermes works, or Plain, which shows Hermes's own words. Tap the line to read the thinking.
- **Kawaii faces** keep or strip the little kaomoji Hermes adds to its thinking.
- A **What's new** sheet appears once per build, and the full changelog is always in Settings.

### More screens

<table>
<tr>
<td align="center" width="25%"><img src="docs/screenshots/chat.png" width="180" alt="A reply in Thermocline dark with a pinned bar"><br><sub>A reply, pinned and quotable</sub></td>
<td align="center" width="25%"><img src="docs/screenshots/find.png" width="180" alt="Search in chat with match count and arrows"><br><sub>Search in chat</sub></td>
<td align="center" width="25%"><img src="docs/screenshots/usage.png" width="180" alt="Provider usage with a weekly limit bar"><br><sub>Provider usage and resets</sub></td>
<td align="center" width="25%"><img src="docs/screenshots/sample.png" width="180" alt="Sign-in screen with Explore a Sample"><br><sub>Sign in, or Explore a Sample</sub></td>
</tr>
</table>

<sub>Every screenshot shows the built-in sample chats. No real conversations.</sub>

## Tips and hidden tricks

**In a chat**

- **Tap the chat title** to see how much of the model's context window is in use. The breakdown estimates how
  much space each category takes and lists the biggest individual items.
- **Swipe left** anywhere in a chat to reveal every message's time, like iMessage.
- **Touch and hold Send** to schedule it: **Send at…** or **Send at next reset**.
- **While a reply runs**, touch and hold Queue for **Guide this reply now**. Tap a queued message to edit it, or
  long-press it to move it back to the message box.
- **Type `/`** for commands, or tap **⌘** for a **Saved | Commands | Skills** sheet. Saved prompts can be added,
  edited, reordered and swiped away there.
- **`/model`** opens the picker; `/model <name>`, `/model <provider>:<name>` and `/model reset` switch directly, and
  `/effort <level>` sets effort. These change the chat's setting on the phone and never reach the model. Other
  commands run on your computer through Hermes, among them `/learn` (learn a skill from a description, a link or this
  chat), `/compress`, `/usage`, `/agents`, `/goal`, `/btw` (a side question that doesn't steer the chat), `/title`
  and `/status`.
- **Edit as New Message** replaced your draft? It isn't gone: tap **Undo** on the bar, or shake the phone.
- **Reply with Quote** on several messages to answer them all in one.
- **Tap a file path** in a reply (`~/…`, `/Users/…`, `/tmp/…`) to open that file from your computer in Quick Look.
- **Tap a `localhost` link** in a reply and it opens on your phone, pointed at your computer's tailnet name. This works
  when the dev server listens on all interfaces (`vite --host`, `next dev -H 0.0.0.0`).

**Around the app**

- **Swipe a chat** right to pin, left to archive, or tap **Select** to change several at once. Archiving a chat with
  pins asks first and keeps the pins.
- **Long-press a notification** to reply without opening the app. Your reply joins the chat's queue.
- **Unsent drafts survive everything:** locking the phone, signing out, re-pairing. Your computer keeps a backup of
  each one, and **Settings → Drafts** recovers drafts from an earlier sign-in.
- **Prometheus links** work from Shortcuts, the Action Button or a dictation keyboard:
  - `prometheus://new/<bot>?text=…` opens a new chat with that text in the draft (nothing is sent)
  - `prometheus://chat/<bot>/<session>` opens a chat
  - `prometheus://` just brings the app forward, keeping your chat and draft

**On your computer**

- `Bridge/run-bridge.sh --pair-code` prints a single-use pairing code for a new phone (five minutes).
- `--list-devices` and `--revoke-device <id>` show and revoke phones; revocation closes that phone's live streams.
- `--push-test` sends a test notification to every registered phone; `--push-log` explains the latest delivery
  decisions, so "why didn't I get it" has an answer.
- `--doctor --json` gives the same checks as the doctor in machine-readable form.

## How it works

```
iPhone app ──HTTPS over your tailnet──▶ Bridge on your computer (127.0.0.1:9131, shared with `tailscale serve`)
                                          └─▶ Hermes gateway (API server + the desktop app's session protocol)
                                                └─▶ Hermes state.db: the same chats the desktop app shows
```

- **The phone** is a native SwiftUI app with a Share extension. It keeps a cache of recent chats, your drafts and an
  outbox, so it opens instantly and nothing you type is lost.
- **The bridge** is a small Python service that runs on Hermes's own Python. It listens only on `127.0.0.1`, signs
  phones in, streams replies, receives uploads, prepares media digests, watches for finished turns to notify you,
  and runs the doctor. On macOS and Linux it runs as a user service from its own release folder; on Windows as a
  scheduled task at logon.
- **Hermes** does the thinking. The bridge uses the same session protocol as the Hermes desktop app, so a chat started
  on the phone is a normal Hermes chat everywhere.
- **Tailscale** is the only way in. `tailscale serve` gives the bridge an HTTPS address that only devices on your
  tailnet can reach.
- **Optional:** a read-only status dashboard on your computer (`http://127.0.0.1:9230`), installed with
  `Status/install.sh` on macOS and by the Windows installer.

## Privacy and security

- **Your chats stay on your gateway.** If you enable notifications, the hosted relay handles a device token and
  encrypted previews. [Privacy policy](PRIVACY.md)
- **Tailnet only.** The bridge binds to `127.0.0.1` and is reached through `tailscale serve`; nothing is published to
  the internet.
- **Per-device sign-in.** Each phone gets its own revocable grant. Pairing codes are single-use, expire in five
  minutes and never grant owner access. Owner actions (Add-ons, Devices, Restart) need a password sign-in through
  Tailscale from the configured owner login, and archiving a bot can require a PIN.
  [Device access](docs/device-access.md)
- **On the phone.** Sign-in tokens live in the iOS Keychain; cached chats use iOS Data Protection and are excluded
  from backups.
- **Sample mode** sends nothing anywhere. Scroll diagnostics are off in App Store builds; if you turn them on, they go
  only to your own gateway.

Full details: [Privacy policy](PRIVACY.md).

## Requirements

| | |
|---|---|
| iPhone | iOS 17 or later (Liquid Glass in the Classic theme needs iOS 26) |
| Computer | macOS, Linux or Windows running Hermes Agent and its gateway |
| Hermes Agent | Tested with **0.23.x**; the doctor warns on other versions |
| Network | Tailscale on the computer and the iPhone, on the same tailnet |
| Optional | ffmpeg for video and audio digests; a matching Apple push key for self-signed builds |
| Building the app | Xcode with the iOS 26 SDK or later, and your own Apple Developer team |

## Setup in detail

The [quick start](#quick-start) covers most installs. The [setup guide](docs/setup.md) has every step with a check,
Windows specifics, and [what to do after an update](docs/setup.md#after-updating-new-code-a-hermes-update-a-pulled-pr).

### On your computer

1. **Hermes Agent** installed and its gateway running (`hermes gateway run`, the desktop app, or the gateway service).
   The bridge uses Hermes's desktop session protocol, so a much older or newer Hermes may not work.
2. **An API server key per bot.** Hermes's API server refuses a bot without `API_SERVER_KEY` in its `.env`. On macOS
   and Linux the bridge adds one automatically to a bot that has never had a key (backing up the `.env` first). To
   opt a bot out, add `# hermes-mobile: no-key` to its `.env`; to turn this off, set `HERMES_MOBILE_AUTO_KEYS=0`.
3. **A dashboard login** for password sign-in, in `~/.hermes/config.yaml`:

   ```yaml
   dashboard:
     basic_auth:
       username: you
       password: a-long-password
   ```

   If Hermes stores a scrypt hash, keep its existing `password_hash` instead of setting a plaintext `password`.
   Nonempty `HERMES_DASHBOARD_BASIC_AUTH_USERNAME`, `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD` and
   `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH` in the Hermes home directory's `.env` override their YAML fields. You
   can also skip passwords entirely and use pairing codes.
4. **The bridge service** from the quick start. On macOS and Linux it runs from
   `~/.local/share/hermes-mobile/releases/<commit>`, so it keeps working even if you cloned into `~/Desktop` or
   `~/Documents`.
5. **Keeping it current.** After pulling new code, wait until no reply is running, then run `Bridge/install.sh` again
   (on Windows, `Windows\Update-HermesMobile.ps1`). It restarts only the bridge, never Hermes. New phone features that
   need new bridge routes stay hidden until that computer's bridge is updated.

### On your iPhone

1. Install Tailscale, sign in to the same tailnet, and keep it connected. Exit Node can stay off. Use the full HTTPS
   address with its port, even on cellular.
2. Sign in with **Password** (the dashboard login) or **Pairing code**. To manage devices, restart Hermes or install
   add-ons, set up [owner mode](docs/setup.md#owner-mode-add-ons-devices-restart) and sign in with Password.
3. Another computer? **Chats → Add gateway** or **Settings → Add Gateway**.

### Attachment limits

Everything you send lands in `<profile>/attachments/mobile/` under its real name for 30 days, so "look at that PDF
again" works later in the chat. Text and code up to 100 KB go inside the message; bigger files are referenced by path.
Documents (PDF, Word, PowerPoint, Excel, OpenDocument, RTF, EPUB) are read with Hermes's own `read_file`.

| Limit | Default | Set by |
|---|---|---|
| All media in one message | 128 MB | Hermes, `gateway.max_inbound_media_bytes` |
| One uploaded file | 2 GB | `HERMES_MOBILE_UPLOAD_MAX_BYTES` on the bridge |
| Photos shown natively per message | 10 | Hermes; the rest go by path, so all of them arrive |
| One photo shown natively | 50 MP | The bridge; a bigger panorama keeps its original and the model sees a scaled copy |
| Attachments kept on the computer | 30 days | `HERMES_MOBILE_ATTACHMENT_DAYS` |

Media digests need `ffmpeg`; set `HM_MEDIA_DIGEST=0` to turn them off. Engines and settings are in
[docs/universal-media.md](docs/universal-media.md#settings).

### Notifications

For the App Store app, allow notifications and open the app once to register your phone. The hosted relay handles
delivery to Apple without requiring an Apple Developer account or push key on your computer. To use only the in-app feed on a bridge without an owner key, set
`HERMES_MOBILE_PUSH_RELAY=off`. The feed works while the app is open or iOS lets it run in the background.

If you sign your own build, configure an APNs key from the same Apple Developer team. A configured owner key takes
precedence over the relay. Keep the `.p8` file somewhere only you can read.

```bash
HERMES_MOBILE_APNS_KEY_PATH=~/.hermes/mobile/apns/AuthKey_ABC123DEFG.p8 \
HERMES_MOBILE_APNS_KEY_ID=ABC123DEFG \
HERMES_MOBILE_APNS_TEAM_ID=ABCDE12345 \
HERMES_MOBILE_APNS_TOPIC=com.yourname.hermesmobile \
Bridge/install.sh
```

Then check delivery with `python3 Bridge/hermes_mobile_bridge.py --push-test` and `--push-log`. Every decision is
logged with its reason. [How notifications work](docs/notifications.md)

## Troubleshooting

| What you see | What it means |
|---|---|
| The app can't connect | Run the doctor on the computer first. Then check Tailscale is on on the phone and the address includes `https://` and the port. |
| A message says "Saved on this phone" | The phone can't reach the bridge right now. Nothing is lost; it sends when the connection is back. [How delivery works](docs/delivery.md) |
| A bot shows no chats | It has no `API_SERVER_KEY`. The bridge adds one within a minute on macOS and Linux; on Windows, add it as the doctor says. |
| Status says Degraded | A platform Hermes is configured for (often Telegram) is failing. The phone itself is fine. |
| "Hermes restarted mid-reply" | The gateway restarted during a reply. Queued messages are safe; tap Continue. |
| A new feature is missing | That computer's bridge is older than the app. Pull and run `Bridge/install.sh` again. |
| No notification arrived | Run `--push-log` on the computer; it says why each one was sent or skipped. |

More in [Things that look broken but aren't](docs/setup.md#things-that-look-broken-but-arent). Still stuck?
[Open an issue](https://github.com/afahmi1/hermes-mobile/issues) with the doctor's output (it never prints secrets).

## Contributing

Issues and pull requests are welcome. A few things make working on Prometheus pleasant:

- **Build it.** Copy `App/Config/Signing.xcconfig.example` to `App/Config/Signing.xcconfig`, set your team and bundle
  ID, and open `App/HermesMobile.xcodeproj` (generated from `App/project.yml` with XcodeGen). The Share extension
  shares an app group with the app, so it needs the same team.
- **Try it without a gateway.** Debug builds run fully offline in demo mode: launch with `-HMDemo 1 -HMTab 0` (Chats;
  1 Bots, 2 Projects, 3 Status, 4 Settings). Add `-HMOpenChat default/demo-thermocline` for a transcript,
  `-HMDemoLive 1` for a running reply, `-HMDemoApproval 1` for the approval sheet, and `-HMNoWhatsNew 1` to skip the
  changelog. The full list is in [DESIGN.md](DESIGN.md#offline-screenshot-qa); none of these exist in Release.
- **Hot reload SwiftUI.** `Tools/hotreload/launch "$UDID"` builds a reload-enabled Debug app on a simulator. Edit a
  view under `App/Sources`, then `Tools/hotreload/wait App/Sources/Views/File.swift` waits until that edit is on
  screen (a couple of seconds on a warm session) or prints the compiler error.
  [Simulator workflow](docs/simulator-iteration.md)
- **Run the tests.** Bridge tests run on Hermes's Python; Swift and UI suites run on one shared simulator:

  ```bash
  source Bridge/hermes-python.sh && hermes_python && (cd Tests && "$PY" -m unittest discover -p 'test_*.py')
  udid="$(Tests/qa-sim.sh)"
  HM_SWIFT_SUITE=Projects bash Tests/run-swift.sh   # one model suite
  bash Tests/run-swift.sh "$udid"                    # everything, including simulator suites
  bash Tests/UI/run-ui.sh "$udid"
  ```

  [What to run before a merge, and the one-simulator rule](docs/testing.md)
- **Design.** [DESIGN.md](DESIGN.md) describes Thermocline's colors, materials and type and how each screen uses
  them. User-facing copy is short and plain. Each build that changes something visible gets a line in
  `App/Sources/Changelog.swift`, and repairs are listed as fixes, never as features (a test enforces it).

### What's in this repo

| Folder | What it is |
|---|---|
| `App/` | The iPhone app (SwiftUI) and its Share extension |
| `Bridge/` | The bridge that connects the app to Hermes Agent, plus its installer, doctor and media tools |
| `Windows/` | Installer, launcher and updater for the bridge on Windows |
| `Status/` | Optional read-only status dashboard for your computer (port 9230) |
| `docs/` | Setup, device access, delivery, notifications, media, message format and testing |
| `Tests/` | Bridge, Swift and UI test suites |
| `Tools/` | Simulator hot reload |
| `Benchmarks/` | Performance measurements and fixtures ([results](docs/benchmarks.html)) |

## Credits and license

Prometheus is an independent app for [Hermes Agent](https://github.com/NousResearch/hermes-agent), which is made by
[Nous Research](https://nousresearch.com). It isn't affiliated with or endorsed by Nous Research.

It builds on the Thermocline design tokens (vendored in `App/Sources/Views/Thermocline.swift`),
[ThinkingOrbs](https://github.com/haplollc/ThinkingOrbs) (MIT) for the orb thinking indicators, and ideas from
[agentic-video](https://github.com/tlq5l/agentic-video) and [video-context](https://github.com/LaloHao/video-context)
(both MIT) for media digests; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Contributor hot reload uses
[InjectionLite](https://github.com/johnno1962/InjectionLite).

This repository doesn't include an open-source license yet, so its code is not licensed for reuse beyond what
GitHub's terms allow. Third-party components keep their own licenses.
