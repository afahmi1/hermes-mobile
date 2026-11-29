# Setup runbook (for people and for agents)

For anyone, human or AI agent, asked to "set this app up for me and my Hermes". Steps are ordered and each one has a
check.

## What the pieces are

```
iPhone app (App/)  ──HTTPS over Tailscale──▶  bridge (Bridge/, port 9131)  ──▶  Hermes gateway  ──▶  ~/.hermes/state.db
```

* The **bridge** runs on the machine that runs Hermes (macOS, Linux or Windows). It has no server or account of its own.
* The phone reaches it only through **Tailscale Serve** (tailnet-only HTTPS). Never expose 9131 to the internet.
* The bridge must run on **Hermes's own Python**. Hermes's package manager keeps that in a committed environment
  under `$HERMES_HOME/installs/…/environments/…/venv`, and moves it on every Hermes update. The launchers
  (`Bridge/run-bridge.sh`, `Windows/Start-HermesMobile.ps1`) look it up at every start. Never pin a Python path in a
  service definition. Never use the in-tree `hermes-agent/venv` either: it's a stale leftover from older installs.

## Steps

0. **Preflight.** Hermes Agent is installed and its gateway is running (`hermes gateway run`, the desktop app, or the
   gateway service). Tailscale is installed and signed in, on the same tailnet, on both the host and the phone.
1. **Install the bridge service.**

   | OS | Command | Service |
   |---|---|---|
   | macOS | `Bridge/install.sh` | launch agent `local.hermes-mobile.bridge` |
   | Linux | `Bridge/install.sh`, then `loginctl enable-linger $USER` | systemd user unit `hermes-mobile-bridge.service` |
   | Windows | `powershell -ExecutionPolicy Bypass -File Windows\Install-HermesMobile.ps1` | scheduled tasks `HermesMobileBridge`, `HermesMobileStatus` |

   * On macOS and Linux the installer copies the bridge to `~/.local/share/hermes-mobile/releases/<commit>` and runs it
     from `…/current`.
   * macOS blocks launch agents from reading `~/Desktop`, `~/Documents` and `~/Downloads`, so a service can't run
     straight from a clone there.
   * **Code-only redeploy:** run `Bridge/install.sh` again. With unchanged settings the service definition is identical
     (it points at the `current` symlink), so the installer skips the launchd reload and restarts the loaded job with
     `launchctl kickstart -k`. That works from automation that can't run `launchctl bootstrap`. A first install, a
     changed setting or port, or an unloaded job still does bootout and bootstrap. On Linux it runs `daemon-reload`
     only when the unit changed, and always restarts. The installer prints which path it took.
   * The installer keeps the three newest releases and never deletes one that a service still runs from.
   * **Phone note plugin.** Both installers (and `Windows\Update-HermesMobile.ps1`) also copy the `prometheus-phone`
     Hermes plugin (`Bridge/hermes_plugin/prometheus-phone`) into the `plugins/` folder of the Hermes home and of every
     profile, and enable it with `hermes plugins enable prometheus-phone`. For each turn it submits, the bridge writes a
     marker to `$HERMES_HOME/mobile/phone-turns/` and removes it when the turn ends; the plugin's `pre_llm_call` hook
     then adds a short note to that turn's user message (never the system prompt), telling the agent the reply will be
     read on a phone: show file contents inline instead of bare paths, commands in code blocks, no `::preview`
     widgets. Desktop turns in the same chat get nothing. Hermes loads a new or changed plugin when the gateway
     restarts (`hermes plugins enable` asks a running gateway to load a first install at once). The doctor's
     `phone-note` line says whether every bot has it.
   * Optional: `Status/install.sh` (macOS) adds the status dashboard on port 9230.
2. **Put it on the tailnet:** `tailscale serve --bg --https=10001 http://127.0.0.1:9131`
3. **Check everything:** `Bridge/run-bridge.sh --doctor`. On Windows: `Windows\Start-HermesMobile.ps1 -Service Bridge --doctor`.
   * You get one ✓/!/✗ line per check, and the exact fix for anything that fails. Add `--json` for machine-readable output.
   * It only reads: it never edits config and never prints secrets.
   * Exit code 0 means the setup is usable. Fix every ✗, then run it again.
4. **Sign the phone in.** In the app, enter the address the doctor printed (`https://<host>.<tailnet>.ts.net:10001`).
   Then either:
   * use the Hermes dashboard login (`dashboard.basic_auth` in `config.yaml`), or
   * use a single-use pairing code from `Bridge/run-bridge.sh --pair-code` (Windows: `… -Service Bridge --pair-code`).

   Never paste a code or password into a chat log.
5. **Done** when the doctor exits 0 and the phone lists the person's chats.

<a id="owner-mode"></a>
## Owner mode (Add-ons, Devices, Restart)

Add-ons (Skills Hub, plugins and MCP), **Settings → Devices**, and **Restart** are owner-only. The bridge advertises
`can_manage_addons` only for a device whose token has owner scope. A pairing code never grants owner scope, and owner
mode is off by default because it is meant for a single-owner bridge.

Set these three variables on the bridge host, then restart the bridge. `HERMES_MOBILE_OWNER_LOGIN` is the tailnet
login Tailscale Serve reports (`tailscale status --json`, or `tailscale whois` on a tailnet address); the bridge
compares it case-insensitively.

macOS / Linux:

```sh
HERMES_MOBILE_OWNER_MANAGED=1 \
HERMES_MOBILE_OWNER_LOGIN="you@example.com" \
HERMES_MOBILE_TRUST_TAILSCALE_SERVE=1 \
Bridge/install.sh
```

Windows (PowerShell; the launcher reads these from the User registry at every start):

```powershell
[Environment]::SetEnvironmentVariable('HERMES_MOBILE_OWNER_MANAGED','1','User')
[Environment]::SetEnvironmentVariable('HERMES_MOBILE_OWNER_LOGIN','you@example.com','User')
[Environment]::SetEnvironmentVariable('HERMES_MOBILE_TRUST_TAILSCALE_SERVE','1','User')
powershell -ExecutionPolicy Bypass -File Windows\Install-HermesMobile.ps1
```

Also set `dashboard.basic_auth.username` and `dashboard.basic_auth.password` in `$HERMES_HOME/config.yaml`
(`hermes config set dashboard.basic_auth.username …` and `hermes config set dashboard.basic_auth.password …`).
Without a password the app can still pair with a code, but it cannot sign in as owner.

Then, on the phone: **Settings → Sign Out**, enter the same Tailscale Serve address, choose **Password** (not
**Pairing code**) and sign in. Tailscale Serve supplies the `Tailscale-User-Login` header; the bridge elevates a
password login only when it arrives through Serve from the configured login, with no Funnel marker. Owner tokens
minted before owner mode was enabled are not upgraded — sign in again.

Verify: `Bridge/run-bridge.sh --doctor` (or the Windows doctor), then `GET /m/capabilities` with the phone's token
should say `can_manage_addons: true`, and **Settings → Add-ons** shows **Skills**, **Plugins** and **MCP**.
`Bridge/run-bridge.sh --issue-token NAME --owner` is a local-only fallback for automation; the app has no token field.

Do not enable owner mode on a shared bridge: one owner then controls Add-ons, devices and restarts for every phone
on it.

**Reinstalling keeps your settings.** `install.sh` writes every `HERMES_MOBILE_*` variable in its environment
(`OWNER_LOGIN`, `OWNER_MANAGED`, `TRUST_TAILSCALE_SERVE`, `WORKSPACE_BOTS`, `PERSONA_HOSTS`, `MANAGEABLE_BOTS`, the push
settings and so on) into the service, except the installer-only `HERMES_MOBILE_LABEL`. If a service with the same label
is already installed, its `HERMES_MOBILE_*` settings are the defaults, and your environment overrides them. A variable
set to the empty string removes that setting. The installer prints the names it kept, never the values. A systemd unit
can't hold a newline in a value; the installer refuses it with a message.

**Uninstall:** run `Bridge/install.sh --uninstall`, or remove the Windows scheduled tasks. The Tailscale route stays
until you run `tailscale serve --https=10001 off`.

## After updating (new code, a Hermes update, a pulled PR)

The bridge doesn't reload itself. Every machine that runs one must be restarted onto the new code, and then checked:

1. **Wait until no reply is running.** `~/.hermes/gateway_state.json` should show `"active_agents": 0`. Restarting
   the bridge mid-reply drops the phone's live stream (the reply keeps going on the Mac and reappears on reload).
2. **Update and restart:**
   * macOS / Linux: from the repo, `Bridge/install.sh`. It copies the new code into
     `~/.local/share/hermes-mobile/releases/<commit>`, points `current` at it, and restarts the service.
     When only the code changed, it restarts in place (`launchctl kickstart` / `systemctl restart`).
   * Windows: `git pull`, then `powershell -ExecutionPolicy Bypass -File Windows\Install-HermesMobile.ps1`. It stops
     the running tasks (and any of their processes left behind) and starts them on the new code; rerunning it keeps
     your settings.
     Hands-off (for an agent over SSH): unpack the new `Bridge`, `Status` and `Windows` folders into a fresh
     `%LOCALAPPDATA%\HermesMobileCompanion.staged`, then run that folder's `Windows\Update-HermesMobile.ps1 -Staged
     <that folder>` as a one-shot scheduled task (`New-ScheduledTaskPrincipal -LogonType S4U`, full `pwsh.exe` or
     `powershell.exe` path; both work). It waits until Hermes is idle, swaps the copy in (keeping anything that lives
     only in the installed folder), restarts both tasks, checks that the *new* bridge answers `/m/ping` (rolling back
     if it doesn't), runs the doctor, deletes the staged folder, and logs UTF-8 to
     `%LOCALAPPDATA%\hermes\mobile\update.log`. Exit 0 means it swapped; 1 means it didn't (the log's last lines say
     why); 2 means the staged folder was missing or incomplete.
3. **Check it's the new code, not just that something answers.** `/m/ping` returning 200 only proves *a* bridge is
   up; the old one answers the same way. Read the version back:
   * macOS: `readlink ~/.local/share/hermes-mobile/current` and the path in
     `~/Library/LaunchAgents/local.hermes-mobile.bridge.plist` (`ProgramArguments`) both name the commit you deployed,
     and `ps` shows the bridge running from that release folder.
   * Windows: the files in `%LOCALAPPDATA%\HermesMobileCompanion\Bridge` match the commit (a file that commit added
     exists, or `Get-FileHash` of `hermes_mobile_bridge.py` equals `git show <commit>:Bridge/hermes_mobile_bridge.py`
     hashed the same way), and `update.log` ends with `done`.
   * Then run the doctor (all ✓) and confirm the phone reconnects (the status dot goes green, a chat loads, and a
     feature that needs the new bridge, such as Branch from Here or Settings → Add-ons, shows up).
4. **Do it on every machine.** A phone signed in to several gateways talks to each machine's own bridge.
5. **Rolling back.** macOS/Linux: point `current` and the service at the previous folder under
   `~/.local/share/hermes-mobile/releases/` (or check out the older commit and run `Bridge/install.sh`), then restart
   the bridge. Windows: the updater keeps the previous copy as `%LOCALAPPDATA%\HermesMobileCompanion.old-<stamp>`
   and rolls back by itself if the new bridge doesn't answer.

**After a Hermes update** (`hermes update`): run the doctor (it reports the Hermes version), then the Python suite on
the new Hermes before trusting transcripts, since Hermes moves internal APIs between releases. The launchers pick up
Hermes's new Python environment on the next start, so restart the bridge after Hermes updates too.

**When the idle wait never ends.** `gateway_state.json`'s `active_agents` can stay above 0 after the work ended (the
gateway only rewrites it on some changes). `Update-HermesMobile.ps1` therefore asks the running gateway for its live
count (`Bridge/gateway_idle.py`, the same `active-work` answer `hermes update` uses) and only falls back to the file
when the gateway can't answer. It logs what is still running every five minutes and gives up after `-WaitMinutes`
(default 180) with the reason. If its last line says the count looks stuck (the file says busy, nothing is listed in
`active_work`, the API server has no runs, and the gateway didn't answer), restart the Hermes gateway from your own
terminal and run the update again. Check by hand with `Windows\Start-HermesMobile.ps1 -Service Idle --once`
(macOS/Linux: `Bridge/run-bridge.sh`'s Python on `Bridge/gateway_idle.py --once`). `-Force` skips the wait; use it
only when you know no reply is running.

An agent running *inside* Hermes can't restart the bridge or gateway that is carrying its own conversation: Hermes
blocks it, because the restart would cut that conversation off. Hand the person the command for their own Terminal,
or update a different machine over SSH.

## Things that look broken but aren't

* **A bot shows no chats or refuses messages.** It has no `API_SERVER_KEY`. On macOS and Linux the bridge adds one
  within a minute. On Windows automatic keys are off, so add it the way the doctor says.
* **Status says Degraded.** A configured platform (often Telegram) is failing on the gateway. Fix or disable that
  platform in Hermes. The phone itself is fine.
* **A message says "Saved on this phone".** The phone can't reach the bridge. Check Tailscale on both ends. Nothing is
  lost; see [delivery.md](delivery.md).
* **"Hermes restarted mid-reply".** The gateway restarted during a reply. Queued messages are safe. Tap Continue.

## Working on the code

* **Restarts.** Don't restart someone's gateway or bridge while replies are running. Check that
  `~/.hermes/gateway_state.json` shows `active_agents == 0` first.
* **Git.** Branch from `main` and open a PR. Never push to `main`.
* **Python tests.** Use Hermes's Python:
  `source Bridge/hermes-python.sh && hermes_python && cd Tests && "$PY" -m unittest discover -p 'test_*.py'`
  (run from inside `Tests/`: the modules import `_isolation`, which only resolves there)
* **Swift tests.** `bash Tests/run-swift.sh <simulator-udid> > build/swift.log; echo $?`. Don't pipe it: piping hides the exit code.
* **Delivery contract.** [delivery.md](delivery.md) says where every outgoing message lives and what survives what.
  Keep it true. `Tests/test_queue_controls.py` proves the bridge side.
* **How replies render.** [message-format.md](message-format.md).
* **TestFlight.** Builds come from `main` only. The full flow is in the README's
  [Release flow](../README.md#release-flow-testflight):
  1. In the PR, bump `CURRENT_PROJECT_VERSION` in `App/Config/Base.xcconfig` and add the build's What's new entry
     (repairs as `.fix`), then run both suites.
  2. Merge to `main`, then archive from a checkout where `HEAD` equals `origin/main`, with `-allowProvisioningUpdates`
     and an App Store Connect API key.
  3. Export with `App/ExportOptions.plist`.
  4. Add the build to every internal tester group. Not all groups get builds automatically.
  5. Update the bridge on every machine (above).
