#!/bin/bash
# cap.sh <outdir> <name> [states...]: capture the running app in light, dark and accessibility-extra-large (light).
# Leaves the simulator in light, default text size.
set -euo pipefail
S=$(cd "$(dirname "$0")" && pwd); U=$(cat "$S/sim.udid"); out=$1; n=$2; shift 2
states=${*:-light dark axl}
mkdir -p "$out"
for st in $states; do
  case $st in
    light) xcrun simctl ui $U content_size large; xcrun simctl ui $U appearance light;;
    dark)  xcrun simctl ui $U content_size large; xcrun simctl ui $U appearance dark;;
    axl)   xcrun simctl ui $U appearance light; xcrun simctl ui $U content_size accessibility-extra-large;;
    axld)  xcrun simctl ui $U appearance dark; xcrun simctl ui $U content_size accessibility-extra-large;;
  esac
  sleep 1.6
  xcrun simctl io $U screenshot "$out/$n-$st.png" >/dev/null 2>&1
done
xcrun simctl ui $U content_size large; xcrun simctl ui $U appearance light
