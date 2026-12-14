#!/bin/bash
# cap.sh <name>: open the connection popover and capture it in light and dark.
set -euo pipefail
cd "$(dirname "$0")"; U=$(cat sim.udid); n=$1
for mode in light dark; do
  xcrun simctl ui $U appearance $mode; sleep 1.2
  axe tap -x 68 -y 84 --udid $U >/dev/null; sleep 1.6
  xcrun simctl io $U screenshot "$n-$mode.png" >/dev/null 2>&1
  axe tap -x 200 -y 700 --udid $U >/dev/null; sleep 0.8
done
