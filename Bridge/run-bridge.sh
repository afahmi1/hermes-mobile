#!/bin/bash
# What launchd (macOS) and systemd (Linux) start. Resolves Hermes's current Python on every start, so a
# Hermes update that moves its environment never leaves the bridge on a stale or deleted interpreter.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=hermes-python.sh
source "$HERE/hermes-python.sh"
if ! hermes_python; then
  echo "$(date '+%Y-%m-%d %H:%M:%S') Hermes Mobile bridge: couldn't find Hermes's Python under ${HERMES_HOME:-$HOME/.hermes}." \
       "Set HERMES_PYTHON in the service definition, or run Bridge/install.sh again." >&2
  exit 78   # EX_CONFIG: launchd/systemd throttle instead of spinning
fi
# launchd and systemd start services with a bare PATH (/usr/bin:/bin...). The bridge looks up media tools
# (ffmpeg, soffice, tesseract) and tells the agent which fileworks recipes work here (fileworks/hint.py), so it
# needs the PATH a terminal on this machine has, or it would call installed tools missing.
for dir in "$HOME/.local/bin" /opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin; do
  if [ -d "$dir" ] && [[ ":$PATH:" != *":$dir:"* ]]; then PATH="$PATH:$dir"; fi
done
export PATH
exec "$PY" "$HERE/hermes_mobile_bridge.py" "$@"
