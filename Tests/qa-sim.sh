#!/bin/bash
# The one simulator this project tests on. Prints its UDID, creating and booting it if needed.
#   Tests/qa-sim.sh            print the UDID (create + boot when missing)
#   Tests/qa-sim.sh --erase    wipe its data (apps, recordings, caches) and boot it again
#   Tests/qa-sim.sh --extras   list every other simulator whose name starts with "Prometheus" or "hm-" (leftovers)
# Never `simctl create` another simulator for a task: see docs/testing.md.
set -euo pipefail
NAME="Prometheus QA"
find_udid() {
  xcrun simctl list devices -j | python3 -c '
import json, sys
name = sys.argv[1]
for runtime, devices in json.load(sys.stdin)["devices"].items():
    for d in devices:
        if d["name"] == name and d.get("isAvailable", True):
            print(d["udid"]); raise SystemExit
' "$NAME"
}
if [ "${1:-}" = "--extras" ]; then
  xcrun simctl list devices | grep -E '^\s+(Prometheus|hm-)' | grep -v "$NAME (" || true
  exit 0
fi
udid=$(find_udid)
if [ -z "$udid" ]; then
  # Newest installed iOS, on a current Pro-sized iPhone: the layout numbers in the suites come from that size.
  runtime=$(xcrun simctl list runtimes -j | python3 -c '
import json, sys
ios = [r for r in json.load(sys.stdin)["runtimes"] if r.get("isAvailable") and r["platform"] == "iOS"]
print(sorted(ios, key=lambda r: [int(x) for x in r["version"].split(".")])[-1]["identifier"])')
  type=$(xcrun simctl list devicetypes -j | python3 -c '
import json, re, sys
pros = [d for d in json.load(sys.stdin)["devicetypes"] if re.fullmatch(r"iPhone \d+ Pro", d["name"])]
print(sorted(pros, key=lambda d: int(d["name"].split()[1]))[-1]["identifier"])')
  udid=$(xcrun simctl create "$NAME" "$type" "$runtime")
fi
if [ "${1:-}" = "--erase" ]; then
  xcrun simctl shutdown "$udid" 2>/dev/null || true
  xcrun simctl erase "$udid"
fi
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" -b >/dev/null 2>&1
echo "$udid"
