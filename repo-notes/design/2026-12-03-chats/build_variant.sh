#!/bin/bash
# build_variant.sh <now|A|B|C>: apply the variant, relaunch, capture light, dark, AXL and search results; save the patch.
set -euo pipefail
D=$(cd "$(dirname "$0")" && pwd); S=$(dirname "$D"); U=$(cat $S/sim.udid); v=$1
R=/Users/zaydk/.t3/worktrees/Prometheus/zayd-design-pass-d74746508a1a789b
python3 $D/variant.py $v
(cd $R && git diff -- App/Sources > $D/$v.patch)
$S/relaunch.sh -HMTab 0 >/dev/null; sleep 2
$S/cap.sh $D $v "light dark"
xcrun simctl ui $U content_size accessibility-extra-large
$S/relaunch.sh -HMTab 0 >/dev/null; sleep 2
xcrun simctl io $U screenshot $D/$v-axl.png >/dev/null 2>&1
xcrun simctl ui $U content_size large
$S/relaunch.sh -HMTab 0 >/dev/null; sleep 2
axe tap -x 200 -y 193 --udid $U >/dev/null; sleep 0.8; axe type "polish" --udid $U; sleep 2.5
xcrun simctl io $U screenshot $D/$v-search.png >/dev/null 2>&1
echo "done $v"
