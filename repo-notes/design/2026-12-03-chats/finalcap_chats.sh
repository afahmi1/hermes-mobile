#!/bin/bash
set -euo pipefail
S=$(cd "$(dirname "$0")" && pwd); D=$S/chats; U=$(cat $S/sim.udid); o=$D/final; mkdir -p $o
$S/relaunch.sh -HMTab 0 >/dev/null; sleep 2; $S/cap.sh $o after "light dark"
xcrun simctl ui $U content_size accessibility-extra-large; $S/relaunch.sh -HMTab 0 >/dev/null; sleep 2; xcrun simctl io $U screenshot $o/after-axl.png >/dev/null 2>&1; xcrun simctl ui $U appearance dark; sleep 1.5; xcrun simctl io $U screenshot $o/after-axld.png >/dev/null 2>&1; xcrun simctl ui $U appearance light; xcrun simctl ui $U content_size large
$S/fresh.sh -HMTab 0 -HMDemoEmpty 1 >/dev/null; sleep 2; $S/cap.sh $o after-empty "light dark"
$S/fresh.sh -HMTab 0 -HMDemoError 1 >/dev/null; sleep 2; $S/cap.sh $o after-error "light dark"
$S/relaunch.sh -HMTab 0 >/dev/null; sleep 3; $S/relaunch.sh -HMTab 0 -HMDemoError 1 >/dev/null; sleep 3; $S/cap.sh $o after-error-cached "light dark"
$S/relaunch.sh -HMTab 0 >/dev/null; sleep 2; axe tap -x 200 -y 193 --udid $U >/dev/null; sleep 0.8; axe type "zzqx" --udid $U; sleep 2; xcrun simctl io $U screenshot $o/after-noresults.png >/dev/null 2>&1
cd $o; python3 -c "
from PIL import Image
fs=['after-light.png','after-dark.png','after-axl.png','after-axld.png','after-empty-light.png','after-empty-dark.png','after-error-light.png','after-error-cached-light.png','after-error-cached-dark.png','after-noresults.png']
ims=[Image.open(f) for f in fs]
w=sum(i.width for i in ims); h=ims[0].height
o=Image.new('RGB',(w,h)); x=0
for i in ims: o.paste(i,(x,0)); x+=i.width
o.resize((w//5,h//5)).save('_check.png')"
echo finalcap done
