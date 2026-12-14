#!/bin/bash
# build_variant.sh <now|A|B|C>: apply the variant, relaunch the dev build, capture light and dark, save the patch.
set -euo pipefail
cd "$(dirname "$0")"; R=~/Developer/prometheus-design-ab; U=$(cat sim.udid); v=$1
python3 variant.py $v
(cd $R && Tools/hotreload/launch $U -HMDemo 1 -HMNoWhatsNew 1 -appTheme thermocline >/dev/null 2>launch-$v.err) || { tail -30 launch-$v.err; exit 1; }
sleep 6
./cap.sh $v
(cd $R && git diff -- App/Sources > ~/.hermes/cache/scratch/r89/$v.patch)
echo "done $v"
