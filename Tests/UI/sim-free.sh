#!/bin/bash
# Exits 0 when nothing else is driving this simulator, 1 (and names the other processes) when something is.
# Usage: Tests/UI/sim-free.sh <udid>
# Installing the app kills a running copy of it: a second test run that installs while another drives the same
# simulator kills that run's app mid-gesture ("Test crashed with signal kill", installcoordinationd in the log).
set -uo pipefail
udid="$1"
# The shells that started this check may carry the same words in their command lines. They are not another run.
mine=" $$ "
p=$$
while [ "${p:-1}" -gt 1 ]; do
  p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
  mine="$mine${p:-1} "
done
others=$(pgrep -fl "xcodebuild test .*id=$udid|simctl install $udid" | while read -r pid rest; do
  [[ "$mine" == *" $pid "* ]] || echo "$pid $rest"
done)
if [ -n "$others" ]; then
  echo "another run is driving simulator $udid; wait for it or stop it:" >&2
  echo "$others" | cut -c1-200 >&2
  exit 1
fi
