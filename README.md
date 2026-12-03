<p align="center">
  <img src="docs/screenshots/hero.png" alt="Prometheus on iPhone: the chat list, a reply with tool steps, bots, status and light mode" width="100%">
</p>

<h1 align="center">Prometheus</h1>

<p align="center">
  <b>Your <a href="https://github.com/NousResearch/hermes-agent">Hermes Agent</a>, in your pocket.</b><br>
  A native iPhone app for every chat, bot and run on your own computer.<br>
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
</p>

<p align="center">
  <a href="https://apps.apple.com/app/prometheus-fire-from-the-gods/id6838232599"><b>Download</b></a> ·
  <a href="#quick-start"><b>Quick start</b></a> ·
  <a href="docs/setup.md"><b>Full setup guide</b></a> ·
  <a href="https://github.com/afahmi1/hermes-mobile/issues"><b>Get help</b></a> ·
  <a href="PRIVACY.md"><b>Privacy</b></a>
</p>

Start something on your computer, put your phone in your pocket, and pick it up from anywhere. Prometheus shows the same
chats the Hermes desktop app does, from the desktop, Telegram, the terminal, T3 and cron jobs, streams replies live with
every tool step, and lets you approve, steer or queue the next message. Switch model, provider and effort per chat, and
the desktop sees the same setting.

There's no Prometheus server and no account. The app talks to a small bridge on **your** computer over your private
Tailscale network, and every chat stays in Hermes's own `state.db`.

```
iPhone app  ──HTTPS over your tailnet──▶  Bridge on your computer (127.0.0.1:9131, shared with `tailscale serve`)
                                             └─▶ Hermes gateway (API server + the desktop app's session protocol)
                                                   └─▶ Hermes state.db: the same chats the desktop app shows
```

> [!TIP]
> **Just looking?** Install the app and tap **Explore a Sample** on the first screen. Every screen works on built-in
> sample chats, with no computer, no account, and nothing leaving your phone.

## Quick start

You need Hermes Agent running on a Mac, Linux or Windows computer, and [Tailscale](https://tailscale.com/download) on that
computer and your iPhone, signed in to the same tailnet.

**1. Install the bridge** on the computer that runs Hermes:

```bash
git clone https://github.com/afahmi1/hermes-mobile.git
cd hermes-mobile
Bridge/install.sh                     # macOS or Linux
```

```powershell
powershell -ExecutionPolicy Bypass -File Windows\Install-HermesMobile.ps1   # Windows
```

**2. Share it on your tailnet** (tailnet-only HTTPS, nothing exposed to the internet):

```bash
tailscale serve --bg --https=10001 http://127.0.0.1:9131
```

**3. Check everything.** The doctor prints one ✓/!/✗ line per check, the exact fix for anything missing, and your address:

```bash
Bridge/run-bridge.sh --doctor         # Windows: Windows\Start-HermesMobile.ps1 -Service Bridge --doctor
```

**4. Sign in on your iPhone.** Open Prometheus, enter the address the doctor printed
(`https://<computer>.<tailnet>.ts.net:10001`), and sign in with your Hermes dashboard login or a single-use
**Pairing code** (`Bridge/run-bridge.sh --pair-code`, valid for five minutes). Your chats appear, and new ones you start on
the phone show up in the desktop app's Recents.

> [!NOTE]
> **Letting your agent set it up?** Point it at [docs/setup.md](docs/setup.md): ordered steps for macOS, Linux and
> Windows, each with a check. Ask it to stop before sign-in so you type your password or pairing code on the phone
> yourself, never into a chat.

## What it does

<table>
<tr><td width="28%"><b>Every chat, every bot</b></td><td>Desktop, phone, Telegram, CLI, T3 and scheduled runs in one list, filtered by source. Pin, archive and batch-select. Several gateways (say, a laptop and a desktop) side by side, each with its own sign-in.</td></tr>
<tr><td><b>Watch it work, live</b></td><td>Replies stream with a timestamp and duration on every tool step, the skills it loaded, and subagent cards with their goal, model and steps. Leave the app or lose signal and the chat catches up when you're back, without duplicates. Work started on the desktop streams to the phone too.</td></tr>
<tr><td><b>Stay in command</b></td><td>Approve risky actions in one tap, answer Hermes's questions, guide the reply that's running, or queue the next message. Queued messages are saved on the phone first and keep one ID across retries, so nothing is lost or sent twice.</td></tr>
<tr><td><b>Notifications that arrive</b></td><td>Every finished reply pushes, wherever the turn started (the phone, the desktop app, T3, the CLI, a cron job), along with failures, approvals and questions. The chat you're reading never notifies. Reply right from the notification. <a href="#notifications">Setup</a></td></tr>
<tr><td><b>Send anything, whole</b></td><td>Photos arrive as the original HEIC at full size, videos and any file type up to 2 GB, uploaded in resumable chunks and verified on arrival. Models that read a format natively get the original at once; others also get a readable copy.</td></tr>
<tr><td><b>Media where Hermes put it</b></td><td>A file path or <code>MEDIA:</code> tag in a reply turns into the picture right under that line. GIFs animate (pause with the button beside them), videos play inline and go fullscreen without restarting, and documents, audio and 3D open in Quick Look.</td></tr>
<tr><td><b>Replies you can use</b></td><td>Full Markdown: tables, callouts, checklists, code with Copy and Wrap. Tap <code>inline code</code> to copy it, select across a whole reply, Copy as Markdown, quote several messages at once.</td></tr>
<tr><td><b>Model, effort and cost, honestly</b></td><td>Switch per chat from the header or with <code>/model</code> and <code>/effort</code>. See what you paid, what your plan covered, and who wrote the last reply. After a fallback the header says so: <i>Grok 4.7 answered · Opus 5.5 next</i>.</td></tr>
<tr><td><b>Fallbacks you can see</b></td><td>Each bot's fallback chain, in order, tagged <b>Plan</b>, <b>Free</b> or <b>Paid per use</b>, so a plan running out never quietly bills an API key.</td></tr>
<tr><td><b>Send later</b></td><td>Touch and hold Send: <b>Send at…</b> a time you pick, or <b>Send at next reset</b> when a plan's limit refills. Your computer holds it, so the phone can be closed.</td></tr>
<tr><td><b>Branch, find, pin</b></td><td><b>Branch from Here</b> on any stored message makes a real Hermes child chat that nests under the original on the desktop. <b>Search in chat</b> covers the whole stored history. Pins work like Telegram's.</td></tr>
<tr><td><b>Projects</b></td><td>Hermes's own Projects with their chats from every client. <b>New chat in &lt;folder&gt;</b> starts one that works in the project's folder.</td></tr>
<tr><td><b>Status, from anywhere</b></td><td>What's running (chats, subagents, cron runs), cron jobs, incidents, provider usage and resets. Restart Hermes or the bridge from the phone, now or when replies finish.</td></tr>
<tr><td><b>Add-ons</b></td><td>Browse and install skills (Skills Hub), plugins and MCP servers. Hermes scans every skill and shows what a plugin or server can reach before you approve. Owner sign-in only: see <a href="docs/setup.md#owner-mode">owner mode</a>.</td></tr>
<tr><td><b>Fast in long chats</b></td><td>Opens on the newest message, scrolls at 120 Hz on ProMotion phones, and stays quick with huge drafts and thousands of messages.</td></tr>
<tr><td><b>Made to be lived in</b></td><td>Thermocline (true black or ash) and Classic themes, Liquid Glass, custom icons, pixel sprites (a swimming salmon, a flapping macaw, a rainbow trout for subagents), and a What's new sheet once per build.</td></tr>
</table>

## Screenshots

<table>
<tr>
<td align="center"><img src="docs/screenshots/chats.png" width="200" alt="Chat list"><br><sub>Chats</sub></td>
<td align="center"><img src="docs/screenshots/chat.png" width="200" alt="A reply, pinned and quotable"><br><sub>A reply, pinned and quotable</sub></td>
<td align="center"><img src="docs/screenshots/live-reply.png" width="200" alt="A live reply with tool steps"><br><sub>A live reply with tools</sub></td>
<td align="center"><img src="docs/screenshots/chat-light.png" width="200" alt="Thermocline light theme"><br><sub>Thermocline, light</sub></td>
</tr>
<tr>
<td align="center"><img src="docs/screenshots/bots.png" width="200" alt="Bots and their models"><br><sub>Bots and their models</sub></td>
<td align="center"><img src="docs/screenshots/status.png" width="200" alt="Status tab"><br><sub>Status</sub></td>
<td align="center"><img src="docs/screenshots/settings.png" width="200" alt="Themes and settings"><br><sub>Themes and settings</sub></td>
<td align="center"><img src="docs/screenshots/whats-new.png" width="200" alt="What's new sheet"><br><sub>What's new, per build</sub></td>
</tr>
</table>

<sub>Every screenshot shows sample chats from Explore a Sample. No real conversations.</sub>

## Setting it up in detail

The [quick start](#quick-start) covers most installs. The [setup guide](docs/setup.md) has every step with a check,
Windows specifics, and what to do after an update.

### On your computer

1. **Hermes Agent** installed and its gateway running (`hermes gateway run`, the desktop app, or the gateway service).
   Tested with Hermes **0.23.x**. The bridge uses Hermes's desktop session protocol, so a much older or newer Hermes may
   not work.
2. **An API server key per bot.** Hermes's API server refuses a bot without `API_SERVER_KEY` in its `.env`. On macOS and
   Linux the bridge adds one automatically to a bot that has never had a key (backing up the `.env` first). To opt a bot
   out, add `# hermes-mobile: no-key` to its `.env`; to turn this off, set `HERMES_MOBILE_AUTO_KEYS=0`.
3. **A dashboard login** for password sign-in, in `~/.hermes/config.yaml`:

   ```yaml
   dashboard:
     basic_auth:
       username: you
       password: a-long-password
   ```

   If Hermes stores a scrypt hash, keep its existing `password_hash` instead of setting a plaintext `password`.
   Nonempty `HERMES_DASHBOARD_BASIC_AUTH_USERNAME`, `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD` and
   `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH` in the Hermes home directory’s `.env` override their corresponding
   YAML fields. You can also use a single-use pairing code.
4. **The bridge service** from the quick start. On macOS and Linux it runs from
   `~/.local/share/hermes-mobile/releases/<commit>`, so it works even when you cloned into `~/Desktop` or `~/Documents`.
   `Status/install.sh` (macOS) adds an optional status dashboard on port 9230.
5. **Keeping it current.** After pulling new code, wait until no reply is running, then run `Bridge/install.sh` again. It
   restarts only the bridge, never Hermes. New phone features that need new bridge routes stay hidden until that
   computer's bridge is updated.

### On your iPhone

1. Install Tailscale, sign in to the same tailnet, and keep it connected. Exit Node can stay off. Use the full HTTPS
   address with its port, even on cellular.
2. Sign in with **Password** (the dashboard login) or **Pairing code**. A pairing code never grants owner access; to
   manage devices, restart Hermes or install Add-ons, set up [owner mode](docs/setup.md#owner-mode) and sign in with
   Password. [Device access and revocation](docs/device-access.md).
3. Another computer? **Chats → Add gateway** or **Settings → Add Gateway**. Tapping a gateway switches chats, status and
   cached history together.

### Attachments

The composer's **+** accepts photos, the camera, video and **Choose file** for anything else. Files keep their original
bytes and type and reach the model the way Hermes's own Telegram and Discord adapters hand files over.

- **Kept for later.** Everything lands in `<profile>/attachments/mobile/` under its real name for 30 days, so "look at that
  PDF again" works later in the chat.
- **Text and code** up to 100 KB go inside the message; bigger files are referenced by path.
- **Documents** (PDF, Word, PowerPoint, Excel, OpenDocument, RTF, EPUB) are read with Hermes's own `read_file`. Pages,
  Keynote and Numbers files come with their built-in PDF preview. Archives come with a "list it first, never run anything
  from it" note.
- **Photos** arrive as the original HEIC, plus a full-resolution JPEG copy for models that can't read HEIC. iCloud-only
  photos are downloaded first, and anything that still can't be read is named instead of silently dropped.

| Limit | Default | Set by |
|---|---|---|
| All media in one message | 128 MB | Hermes, `gateway.max_inbound_media_bytes` |
| One uploaded file | 2 GB | `HERMES_MOBILE_UPLOAD_MAX_BYTES` on the bridge |
| Native images per message | 10 | Hermes; the rest go by path, so all of them arrive |
| One photo shown natively | 50 MP | The bridge; a bigger panorama keeps its original and the model sees a scaled copy |

### Notifications

With an APNs key, the bridge can notify a suspended phone when a reply, failure, approval, question or long task
arrives. Without a key, the app polls a short-lived feed for those same events, including work started on the desktop
or by cron. This works while the app is active or iOS still lets it run in the background. The phone suppresses alerts
for the chat on screen. Choose which kinds to receive in **Settings → Notifications**.

Push needs an APNs key from the Apple Developer team that signs the app, so it's for the app's owner and for anyone who
builds Prometheus under their own team. Put the `.p8` key somewhere only you can read and give the bridge its details:

```bash
HERMES_MOBILE_APNS_KEY_PATH=~/.hermes/mobile/apns/AuthKey_ABC123DEFG.p8 \
HERMES_MOBILE_APNS_KEY_ID=ABC123DEFG \
HERMES_MOBILE_APNS_TEAM_ID=ABCDE12345 \
HERMES_MOBILE_APNS_TOPIC=com.yourname.hermesmobile \
Bridge/install.sh
```

Every decision is logged with its reason, so "why didn't I get it" has an answer:

```bash
python3 Bridge/hermes_mobile_bridge.py --push-log
```

### Slash commands and skills

Type `/`, or tap ⌘ for a **Saved | Commands | Skills** sheet. Commands like `/learn`, `/status`, `/agents` and
`/compress` run on your computer instead of going to the model. `/model`, `/model <provider>:<name>`, `/model reset` and
`/effort <level>` switch the model; mid-reply, the change applies to the next message. On a bot, **Teach a skill** writes a
new skill.

### Finding and organizing chats

**Chats** shows every conversation you can continue. **Desktop & phone** narrows to those clients, **Telegram** to
Telegram, and **Everything** adds scheduled, subagent and tool runs. **Archived** holds what you put away. Swipe left to
archive, right to pin, or tap **Select** to change several at once.

## Troubleshooting

| What you see | What it means |
|---|---|
| The app can't connect | Run the doctor on the computer first. Then check Tailscale is on on the phone and the address includes `https://` and the port. |
| A message says "Saved on this phone" | The phone can't reach the bridge right now. Nothing is lost; it sends when the connection is back. [How delivery works](docs/delivery.md) |
| A bot shows no chats | It has no `API_SERVER_KEY`. The bridge adds one within a minute on macOS and Linux; on Windows, add it as the doctor says. |
| Status says Degraded | A platform Hermes is configured for (often Telegram) is failing. The phone itself is fine. |
| "Hermes restarted mid-reply" | The gateway restarted during a reply. Queued messages are safe; tap Continue. |
| A new feature is missing | That computer's bridge is older than the app. Pull and run `Bridge/install.sh` again. |

Still stuck? [Open an issue](https://github.com/afahmi1/hermes-mobile/issues) with the doctor's output (it never prints
secrets).

## Privacy

We operate no servers and do not track you. Scroll diagnostics are off by default in TestFlight and App Store builds. If you enable sharing in Settings, reports go to your own gateway. Demo Mode collects no scroll diagnostics. Prometheus talks only to the Hermes gateway you sign in to, usually
your own computer on your private network. Before your first real sign-in the app tells you where your messages go and
asks you to agree. [Privacy policy](PRIVACY.md)

## What's in this repo

| Folder | What it is |
|---|---|
| `App/` | The iPhone app (SwiftUI) and its Share extension |
| `Bridge/` | The bridge that connects the app to Hermes Agent, plus its installer and doctor |
| `Windows/` | Installer and launcher for the bridge on Windows |
| `Status/` | Optional status dashboard for your computer (port 9230) |
| `docs/` | Setup guide, device access, delivery and message format |
| `Benchmarks/` | Performance measurements and fixtures, including the chat scroll benchmark |
| `Tests/` | Bridge and app test suites ([how to run them, and the one-simulator rule](docs/testing.md)) |

Prometheus is an independent app for Hermes Agent. Hermes Agent is made by [Nous Research](https://nousresearch.com).
