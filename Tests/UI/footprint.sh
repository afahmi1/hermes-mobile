#!/bin/bash
# Samples the demo app's memory on the simulator while a test or gate run drives it: phys_footprint (what jetsam
# limits) and its peak, every few seconds. RSS counts the simulator runtime's shared pages, so it is not used here.
# Usage: Tests/UI/footprint.sh <udid> <out.tsv> [interval-seconds] [max-seconds]
#   Run it in the background next to Tests/UI/scroll-gate.sh. It follows relaunches (every scenario launches the app
#   again) and stops after max-seconds (default 1800). Columns: unix time, pid, footprint MB, peak MB.
set -uo pipefail
udid="$1"; out="$2"; every="${3:-3}"; limit="${4:-1800}"
end=$(( $(date +%s) + limit ))
printf "time\tpid\tfootprint_mb\tpeak_mb\n" > "$out"
while [ "$(date +%s)" -lt "$end" ]; do
  pid=$(pgrep -f "CoreSimulator/Devices/$udid/.*/Hermes.app/Hermes" | head -1)
  if [ -n "$pid" ]; then
    footprint --noCategories -f bytes "$pid" 2>/dev/null | awk -v t="$(date +%s)" -v p="$pid" '
      /phys_footprint:/ { now = $2 }
      /phys_footprint_peak:/ { peak = $2 }
      END { if (now > 0) printf "%s\t%s\t%.1f\t%.1f\n", t, p, now / 1048576, peak / 1048576 }' >> "$out"
  fi
  sleep "$every"
done
