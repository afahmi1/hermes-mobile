#!/bin/bash
# relaunch.sh <app args...>: rebuild incrementally and relaunch the hot reload app on my simulator.
set -euo pipefail
S=$(cd "$(dirname "$0")" && pwd); U=$(cat "$S/sim.udid")
cd /Users/zaydk/.t3/worktrees/Prometheus/zayd-design-pass-d74746508a1a789b
Tools/hotreload/launch $U -HMDemo 1 -HMNoWhatsNew 1 -appTheme thermocline "$@" > "$S/launch.log" 2>&1 || { tail -40 "$S/launch.log"; exit 1; }
sleep 4; echo relaunched
