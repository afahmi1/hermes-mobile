#!/bin/bash
# Install the Hermes Mobile bridge as a per-user service: a launch agent on macOS, a systemd user service on Linux.
# (Windows: Windows/Install-HermesMobile.ps1.)
#
#   ./install.sh            install (or update) and start it
#   ./install.sh --uninstall stop and remove it
#
# A code-only redeploy (same settings, so the same service definition) needs no launchd reload: macOS restarts the
# loaded job with `launchctl kickstart -k`, so it works from automation that can't run `launchctl bootstrap`.
# bootout + bootstrap run only on a first install, a changed definition, or when the job isn't loaded. On Linux,
# daemon-reload runs only when the unit changed and the service is always restarted. Which path ran is printed.
#
# Env overrides: HERMES_HOME (default ~/.hermes), HERMES_PYTHON (Hermes's venv python),
# HERMES_MOBILE_PORT (default 9131), HERMES_MOBILE_LABEL (default local.hermes-mobile.bridge),
# HERMES_MOBILE_PROJECTS_CATALOG (optional absolute path to a project catalog JSON; off if unset),
# HERMES_MOBILE_WORKSPACES (optional JSON, off if unset: {"<catalog project id>": ["<exact bot id>", ...]}
# opts those project/bot pairs in to Project instructions, files, chats and output files. Needs the catalog.
# Single owner only. Paired phones can chat and approve tools, while owner grants control workspace changes.
# Do not enable it on a shared or multi-user bridge.)
# Every other HERMES_MOBILE_* variable in your environment (HERMES_MOBILE_OWNER_LOGIN, _OWNER_MANAGED,
# _TRUST_TAILSCALE_SERVE, _WORKSPACE_BOTS, _PERSONA_HOSTS, _MANAGEABLE_BOTS, ...) is written into the service too,
# except installer-only HERMES_MOBILE_LABEL. If a service with the same label is already installed, its
# HERMES_MOBILE_* settings are the defaults, so re-running never loses configuration; your environment wins, and
# a variable set to the empty string removes that setting. Only setting names are printed, never values.
# Push notifications (optional, see README "Push notifications"): HERMES_MOBILE_APNS_KEY_PATH (the .p8),
# HERMES_MOBILE_APNS_KEY_ID, HERMES_MOBILE_APNS_TEAM_ID and HERMES_MOBILE_APNS_TOPIC (the app's bundle ID;
# defaults to HERMES_BUNDLE_ID from App/Config/Signing.xcconfig). Set all three of key path, key ID and team ID or none.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
PORT="${HERMES_MOBILE_PORT:-9131}"
LABEL="${HERMES_MOBILE_LABEL:-local.hermes-mobile.bridge}"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HERMES_HOME/mobile/bridge.log"

OS="$(uname -s)"
UNIT="$HOME/.config/systemd/user/hermes-mobile-bridge.service"

if [[ "${1:-}" == "--uninstall" ]]; then
  if [[ "$OS" == "Linux" ]]; then
    systemctl --user disable --now hermes-mobile-bridge.service 2>/dev/null || true
    rm -f "$UNIT"; systemctl --user daemon-reload 2>/dev/null || true
  else
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    rm -f "$PLIST"
  fi
  echo "Removed the bridge service. (Your Tailscale serve route, if any, is still there: tailscale serve --https=10001 off)"
  exit 0
fi

# The bridge runs on Hermes's own Python (it uses Hermes's gateway client). run-bridge.sh resolves it again at
# every start, so a Hermes update that moves its environment never strands the service.
# shellcheck source=hermes-python.sh
source "$HERE/hermes-python.sh"
if ! hermes_python; then
  echo "Couldn't find Hermes's Python under $HERMES_HOME (is Hermes Agent installed?)." >&2
  echo "Set HERMES_PYTHON=/path/to/python and run again." >&2
  exit 1
fi
# Settings: the installed service's HERMES_MOBILE_* values are defaults, the caller's environment overrides.
# install_env.py prints NAME NUL VALUE NUL records (and the names it carried over, on stderr).
MOBILE_NAMES=()
if [[ "$OS" == "Linux" ]]; then EXISTING_FLAG=(--unit "$UNIT"); else EXISTING_FLAG=(--plist "$PLIST"); fi
while IFS= read -r -d '' _name && IFS= read -r -d '' _val; do
  export "$_name=$_val"
  MOBILE_NAMES+=("$_name")
done < <("$PY" "$HERE/install_env.py" "${EXISTING_FLAG[@]}")
PORT="${HERMES_MOBILE_PORT:-9131}"
# install_env.py leaves a temporary HERMES_MOBILE_STATE_DIR (a test's) out of the service; drop it here too, so the
# doctor below checks the state the service will really use.
if [[ " ${MOBILE_NAMES[*]-} " != *" HERMES_MOBILE_STATE_DIR "* ]]; then unset HERMES_MOBILE_STATE_DIR; fi

# Run from a private copy, not from the clone: macOS refuses launch agents access to ~/Desktop, ~/Documents and
# ~/Downloads (where people clone things), and a copy keeps running while you edit or pull the repo.
SRC="$HERE"
STAMP="$(git -C "$SRC/.." rev-parse --short=12 HEAD 2>/dev/null || date +%Y%m%d%H%M%S)"
SHARE="${XDG_DATA_HOME:-$HOME/.local/share}/hermes-mobile"
REL="$SHARE/releases/$STAMP"
mkdir -p "$REL/Bridge"
chmod 700 "$SHARE" "$SHARE/releases" 2>/dev/null || true
if command -v rsync >/dev/null; then
  rsync -a --delete --exclude __pycache__ "$SRC/" "$REL/Bridge/"
else
  rm -rf "$REL/Bridge" && cp -R "$SRC" "$REL/Bridge" && rm -rf "$REL/Bridge/__pycache__"
fi
ln -sfn "$REL" "$SHARE/current"
HERE="$SHARE/current/Bridge"
chmod +x "$HERE/run-bridge.sh"

# `hm-project`: the CLI Hermes runs to make a project from a chat. Wrapper resolves Hermes's Python at run time
# (like run-bridge.sh), so a Hermes update never strands it. It talks to the bridge on 127.0.0.1 with a signed
# local-only header, so it needs no key or PIN.
BIN_DIR="$HOME/.local/bin"
mkdir -p "$BIN_DIR"
# Only the paths are fixed here, never the interpreter: Hermes moves its environment on every update, so a baked-in
# python path left hm-project pointing at a deleted venv. The lookup uses this install's Hermes home (a bot's
# terminal may set HERMES_HOME to its profile), and HERMES_PYTHON (set now or at run time) still wins.
printf -v _q_here '%q' "$HERE"
printf -v _q_home '%q' "$HERMES_HOME"
_py_default=""
if [[ -n "${HERMES_PYTHON:-}" ]]; then printf -v _py_default ': ${HERMES_PYTHON:=%q}' "$HERMES_PYTHON"; fi
cat > "$BIN_DIR/hm-project" <<WRAP
#!/bin/bash
source $_q_here/hermes-python.sh
$_py_default
_home=$_q_home
HERMES_HOME="\$_home" hermes_python || {
  echo "hm-project: couldn't find Hermes's Python under \$_home. Run Bridge/install.sh again." >&2; exit 78; }
exec "\$PY" $_q_here/hm_project.py "\$@"
WRAP
chmod +x "$BIN_DIR/hm-project"

# The shared skill that tells every bot when and how to make a project from a chat.
SKILL_SRC="$(cd "$SRC/.." && pwd)/SharedSkills/prometheus-projects/SKILL.md"
SKILL_DST="$HERMES_HOME/shared-skills/common/prometheus-projects"
if [[ -f "$SKILL_SRC" ]]; then
  mkdir -p "$SKILL_DST"
  cp "$SKILL_SRC" "$SKILL_DST/SKILL.md"
  echo "Installed the prometheus-projects skill into $SKILL_DST"
fi
# The prometheus-phone Hermes plugin tells the agent when a message came from the phone, so it writes the reply for
# one. Copied into every bot's plugins folder and enabled with `hermes plugins enable`; never fails the install.
"$PY" "$HERE/bridge_phone_context.py" install --home "$HERMES_HOME" || true
# Keep the three newest releases; older copies are dead weight. Never remove one a service still runs from.
in_use="$(cat "$HOME"/Library/LaunchAgents/*hermes-mobile*.plist "$HOME"/.config/systemd/user/hermes-mobile*.service 2>/dev/null || true)"
ls -1dt "$SHARE/releases"/*/ 2>/dev/null | tail -n +4 | while read -r old; do
  old="${old%/}"
  [[ "$old" == "$REL" ]] && continue
  grep -qF "$old/" <<<"$in_use" && continue
  rm -rf "$old"
done
echo "Installed to $REL"
VERSION="$(cd "$HERMES_HOME/hermes-agent" && "$PY" -c "import hermes_cli; print(hermes_cli.__version__)" 2>/dev/null || echo unknown)"
echo "Hermes Python: $PY (hermes-agent $VERSION)"
case "$VERSION" in 0.23.*) ;; *) echo "Note: built and tested against Hermes 0.23.x; other versions may not work." ;; esac

# The bridge reaches each profile through the gateway API server; it needs API_SERVER_KEY set.
if ! grep -q '^API_SERVER_KEY=' "$HERMES_HOME/.env" 2>/dev/null; then
  echo "Warning: no API_SERVER_KEY in $HERMES_HOME/.env, so the gateway API server won't answer the bridge." >&2
fi

ours() { if [[ "$OS" == "Linux" ]]; then systemctl --user is-active --quiet hermes-mobile-bridge.service; else launchctl list "$LABEL" >/dev/null 2>&1; fi; }
if command -v lsof >/dev/null && lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1 && ! ours; then
  echo "Port $PORT is already in use by something else. Pick another with HERMES_MOBILE_PORT=..." >&2
  exit 1
fi

# Push notifications (optional, see README "Push notifications"): all three of key path, key ID and team ID, or none.
TOPIC="${HERMES_MOBILE_APNS_TOPIC:-}"
if [[ -n "${HERMES_MOBILE_APNS_KEY_PATH:-}" ]]; then
  if [[ -z "${HERMES_MOBILE_APNS_KEY_ID:-}" || -z "${HERMES_MOBILE_APNS_TEAM_ID:-}" ]]; then
    echo "Push needs HERMES_MOBILE_APNS_KEY_ID and HERMES_MOBILE_APNS_TEAM_ID as well as the key path." >&2
    exit 1
  fi
  if [[ -z "$TOPIC" && -f "$SRC/../App/Config/Signing.xcconfig" ]]; then
    TOPIC="$(sed -n 's#^[[:space:]]*HERMES_BUNDLE_ID[[:space:]]*=[[:space:]]*\([^[:space:]/]*\).*#\1#p' "$SRC/../App/Config/Signing.xcconfig" | head -1)"
    # Names, not values. Builds from before the app reported its own bundle ID use this topic; a TestFlight build
    # signed by another team has a different bundle ID, so set HERMES_MOBILE_APNS_TOPIC for those.
    if [[ -n "$TOPIC" ]]; then
      echo "HERMES_MOBILE_APNS_TOPIC taken from App/Config/Signing.xcconfig (HERMES_BUNDLE_ID) for app builds that don't report their own."
    fi
  fi
fi

# The settings to write: everything collected above, except the port (the template carries it) and the push
# settings when push is off. The topic may have come from Signing.xcconfig.
if [[ -n "${HERMES_MOBILE_APNS_KEY_PATH:-}" && -n "$TOPIC" ]]; then export HERMES_MOBILE_APNS_TOPIC="$TOPIC"; MOBILE_NAMES+=(HERMES_MOBILE_APNS_TOPIC); fi
WRITE_NAMES=()
for _name in "${MOBILE_NAMES[@]+"${MOBILE_NAMES[@]}"}"; do
  [[ "$_name" == HERMES_MOBILE_PORT ]] && continue
  [[ "$_name" == HERMES_MOBILE_APNS_* && -z "${HERMES_MOBILE_APNS_KEY_PATH:-}" ]] && continue
  [[ " ${WRITE_NAMES[*]-} " == *" $_name "* ]] && continue
  if [[ "$OS" == "Linux" && "${!_name}" == *[[:cntrl:]]* ]]; then
    echo "$_name has a newline or control character, which a systemd unit can't hold. Put it on one line." >&2
    exit 1
  fi
  WRITE_NAMES+=("$_name")
done

mkdir -p "$HERMES_HOME/mobile"
if [[ "$OS" == "Linux" ]]; then
  # A systemd user service. `loginctl enable-linger $USER` keeps it running when you're logged out.
  mkdir -p "$(dirname "$UNIT")"
  NEW_UNIT="$(mktemp "${TMPDIR:-/tmp}/hermes-mobile-unit.XXXXXX")"
  trap 'rm -f "$NEW_UNIT"' EXIT
  {
    echo "[Unit]"
    echo "Description=Hermes Mobile bridge (phone companion for Hermes Agent)"
    echo "After=network-online.target"
    echo
    echo "[Service]"
    echo "ExecStart=/bin/bash $HERE/run-bridge.sh"
    echo "Environment=HERMES_HOME=$HERMES_HOME"
    echo "Environment=HERMES_MOBILE_PORT=$PORT"
    [[ -n "${HERMES_PYTHON:-}" ]] && echo "Environment=HERMES_PYTHON=$HERMES_PYTHON"
    for _name in "${WRITE_NAMES[@]+"${WRITE_NAMES[@]}"}"; do
      _val="${!_name}"
      _val="${_val//\\/\\\\}"; _val="${_val//\"/\\\"}"; _val="${_val//%/%%}"
      echo "Environment=\"$_name=$_val\""
    done
    echo "Restart=always"
    echo "RestartSec=5"
    echo "StandardOutput=append:$LOG"
    echo "StandardError=append:$LOG"
    echo
    echo "[Install]"
    echo "WantedBy=default.target"
  } > "$NEW_UNIT"
  # daemon-reload only when the unit changed; the service is always restarted so the new release runs.
  if [[ -f "$UNIT" ]] && cmp -s "$NEW_UNIT" "$UNIT"; then
    echo "Service definition unchanged: restarting without a daemon-reload."
  else
    cp "$NEW_UNIT" "$UNIT"
    systemctl --user daemon-reload
    echo "Service definition changed: unit installed and daemon reloaded."
  fi
  systemctl --user enable --now hermes-mobile-bridge.service
  systemctl --user restart hermes-mobile-bridge.service
else
  mkdir -p "$HOME/Library/LaunchAgents"
  # Build the new definition aside; only replace the installed one if it really differs.
  NEW_PLIST="$(mktemp "${TMPDIR:-/tmp}/hermes-mobile-plist.XXXXXX")"
  trap 'rm -f "$NEW_PLIST"' EXIT
  sed -e "s#__LABEL__#$LABEL#g" -e "s#__RUNNER__#$HERE/run-bridge.sh#g" \
      -e "s#__PORT__#$PORT#g" -e "s#__LOG__#$LOG#g" -e "s#__HERMES_HOME__#$HERMES_HOME#g" \
      "$HERE/hermes-mobile-bridge.plist.template" > "$NEW_PLIST"
  if [[ -n "${HERMES_PYTHON:-}" ]]; then
    plutil -insert EnvironmentVariables.HERMES_PYTHON -string "$HERMES_PYTHON" "$NEW_PLIST"
  fi
  for _name in "${WRITE_NAMES[@]+"${WRITE_NAMES[@]}"}"; do
    plutil -insert "EnvironmentVariables.$_name" -string "${!_name}" "$NEW_PLIST"
  done
  plutil -lint "$NEW_PLIST" >/dev/null
  # `current` is a symlink and the plist points through it, so a code-only update leaves the definition identical.
  # Then kickstart (restart from the loaded definition) is enough: no bootout/bootstrap, which sandboxed
  # automation can't run.
  if [[ -f "$PLIST" ]] && launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 \
     && "$PY" -c 'import plistlib, sys
a, b = (plistlib.load(open(p, "rb")) for p in sys.argv[1:3])
sys.exit(0 if a == b else 1)' "$PLIST" "$NEW_PLIST" 2>/dev/null; then
    echo "Service definition unchanged: restarting with kickstart (no bootstrap)."
    launchctl kickstart -k "gui/$(id -u)/$LABEL"
  else
    echo "Service definition new or changed: installing it with bootout and bootstrap."
    cp "$NEW_PLIST" "$PLIST"
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    # bootout returns before launchd has finished unloading the job, and a bootstrap that lands in that
    # window fails with "Bootstrap failed: 5: Input/output error", leaving the bridge down with no service
    # loaded. Wait for the job to be gone, then retry the bootstrap a few times.
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || break
      sleep 0.5
    done
    _booted=0
    for _try in 1 2 3 4 5; do
      if launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; then _booted=1; break; fi
      sleep 1
    done
    if [[ "$_booted" != 1 ]]; then
      launchctl bootstrap "gui/$(id -u)" "$PLIST"  # last try, with launchd's own error shown
    fi
  fi
fi
sleep 2
if curl -fsS "http://127.0.0.1:$PORT/m/ping" >/dev/null; then
  echo "Bridge running on http://127.0.0.1:$PORT (log: $LOG)."
else
  echo "The bridge didn't answer yet; check $LOG" >&2
fi
echo
echo "Checking everything the phone needs:"
HERMES_MOBILE_PORT="$PORT" "$HERE/run-bridge.sh" --doctor || true
cat <<MSG

If Tailscale isn't serving it yet (tailnet only, real HTTPS, nothing exposed to the internet):
  tailscale serve --bg --https=10001 http://127.0.0.1:$PORT
Then in the app, sign in with https://<this-machine>.<your-tailnet>.ts.net:10001 using your Hermes dashboard
username and password, or a one-time pairing code:
  $HERE/run-bridge.sh --pair-code
MSG
