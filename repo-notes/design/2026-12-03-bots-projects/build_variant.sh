#!/bin/bash
set -euo pipefail
D=$(cd "$(dirname "$0")" && pwd); S=$(dirname "$D"); U=$(cat $S/sim.udid); v=$1
R=/Users/zaydk/.t3/worktrees/Prometheus/zayd-design-pass-d74746508a1a789b
python3 $D/variant.py $v
(cd $R && git diff -- App/Sources > $D/$v.patch)
$S/relaunch.sh -HMTab 1 >/dev/null; sleep 3
$S/cap.sh $D $v "light dark"
xcrun simctl ui $U content_size accessibility-extra-large
$S/relaunch.sh -HMTab 1 >/dev/null; sleep 3
xcrun simctl io $U screenshot $D/$v-axl.png >/dev/null 2>&1
xcrun simctl ui $U content_size large
echo "done $v"
