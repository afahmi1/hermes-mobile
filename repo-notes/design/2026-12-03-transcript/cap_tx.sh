#!/bin/bash
# cap_tx.sh <outdir> <prefix> [axl]: transcript states (base, draft, live, approval) in light and dark; axl adds AXL of base and draft.
set -uo pipefail
S=$(cd "$(dirname "$0")" && pwd); U=$(cat $S/sim.udid); o=$1; p=$2; mkdir -p $o
C="-HMOpenChat default/demo-thermocline"
run() { name=$1; shift; $S/relaunch.sh $C "$@" >/dev/null || echo "launch failed $name"; sleep 3; $S/cap.sh $o $p-$name "light dark"; }
run base
run draft -HMDemoDraft 1
run live -HMDemoLive 1
run approval -HMDemoLive 1 -HMDemoApproval 1
if [[ "${3:-}" == axl ]]; then
  xcrun simctl ui $U content_size accessibility-extra-large
  $S/relaunch.sh $C -HMDemoDraft 1 >/dev/null; sleep 3; xcrun simctl io $U screenshot $o/$p-draft-axl.png >/dev/null 2>&1
  $S/relaunch.sh $C -HMDemoLive 1 -HMDemoApproval 1 >/dev/null; sleep 3; xcrun simctl io $U screenshot $o/$p-approval-axl.png >/dev/null 2>&1
  xcrun simctl ui $U content_size large
fi
echo done
