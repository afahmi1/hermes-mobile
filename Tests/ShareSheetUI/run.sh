#!/bin/bash
# Exercise the share extension with an isolated fixture account on the QA simulator.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
udid=$(bash "$root/Tests/qa-sim.sh")
out=$(mktemp -d "${TMPDIR:-/tmp}/prometheus-share-ui.XXXXXX")
echo "Share-sheet test results: $out"
trap 'rm -rf "$out/app-build" "$out/driver-build" "$out/App"' EXIT
cp -R "$root/Tests/ShareSheetUI/." "$out/"
cd "$out"
xcodegen generate
# Give the fixture extension its own name in the system share sheet. Other
# Prometheus builds can remain installed on this simulator.
git -C "$root" ls-files -z App | tar -C "$root" -cf - --null -T - | tar -xf -
for plist in App/Resources/Info.plist App/ShareExtension/Info.plist; do
  /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName Prometheus QA Share' "$plist"
done
xcodebuild -project "$out/App/HermesMobile.xcodeproj" -scheme HermesMobile -configuration Debug \
  -destination "id=$udid" -derivedDataPath "$out/app-build" HERMES_BUNDLE_ID=local.prometheus.shareqa build
product="$out/app-build/Build/Products/Debug-iphonesimulator/Hermes.app"
bundle=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$product/Info.plist")
xcrun simctl install "$udid" "$product"
group=$(xcrun simctl get_app_container "$udid" "$bundle" "group.$bundle")
cp directory.json "$group/directory.json"
touch "$out/started"
xcodebuild -project ShareDrive.xcodeproj -scheme Driver -destination "id=$udid" \
  -parallel-testing-enabled NO -derivedDataPath "$out/driver-build" -resultBundlePath "$out/tests.xcresult" test
python3 - "$group" "$out/started" <<'PY'
import json
from pathlib import Path
import sys

group, started = map(Path, sys.argv[1:])
fresh = [p for p in (group / "Shares").glob("*/manifest.json")
         if p.stat().st_mtime_ns >= started.stat().st_mtime_ns]
assert len(fresh) == 1, f"Expected one newly committed share, found {len(fresh)}"
share = json.loads(fresh[0].read_text())
assert share["server"] == "https://share-fixture.invalid"
assert share["target"]["session"] == "demo-share"
assert len(share["items"]) == 1
item = share["items"][0]
image = fresh[0].parent / "files" / item["file"]
assert item["kind"] == "photo" and image.stat().st_size == item["size"] > 0
assert share["text"].startswith("Share sheet test message ")
print("Verified the message and destination in the committed share")
PY
