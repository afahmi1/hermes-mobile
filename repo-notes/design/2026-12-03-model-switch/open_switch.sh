#!/bin/bash
# open_switch.sh <outprefix>: relaunch with the pending-switch fixture, open the Thermocline chat by tap, capture.
S=$(cd "$(dirname "$0")" && pwd); U=$(cat $S/sim.udid); o=$1
$S/relaunch.sh -HMDemoDraft 1 -HMDemoSwitch 1 >/dev/null; sleep 4
axe tap --label "Thermocline polish for Prometheus" --udid $U >/dev/null 2>&1 || axe tap -x 200 -y 350 --udid $U >/dev/null
sleep 3
