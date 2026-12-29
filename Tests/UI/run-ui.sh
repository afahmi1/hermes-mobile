#!/bin/bash
# Real taps and scrolls against the Debug app in demo mode, on a headless simulator. No Simulator window needed.
# Usage: Tests/UI/run-ui.sh [simulator-udid] [-only-testing:HMUITests/HMUITests/<test>]
# The generated HMUITests.xcodeproj and the build folders stay out of git.
set -euo pipefail
cd "$(dirname "$0")/../.."
udid="${1:-$(Tests/qa-sim.sh)}"
[ $# -gt 0 ] && shift
work="${TMPDIR:-/tmp}/hermes-ui-tests-$udid"
xcodebuild -project App/HermesMobile.xcodeproj -scheme HermesMobile -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$work/app" build CODE_SIGNING_ALLOWED=NO HERMES_BUNDLE_ID=com.example.hermesmobile
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" >/dev/null
# Installing kills a copy of the app that another run is driving on this simulator.
bash Tests/UI/sim-free.sh "$udid" || exit 4
xcrun simctl install "$udid" "$work/app/Build/Products/Debug-iphonesimulator/Hermes.app"
(cd Tests/UI && xcodegen generate >/dev/null)
# Seed the selected simulator, not the test runner's background pasteboard.
selection=""
for arg in "$@"; do
  [[ "$arg" != -only-testing:* ]] || selection+="$arg "
done
if [[ -z "$selection" || "$selection" == *"-only-testing:HMUITests "* \
      || "$selection" == *"-only-testing:HMUITests/BotIdentityUITests "* \
      || "$selection" == *"/testLongPersonalityPreservesExactTextThroughTypingPasteAndUndo "* ]]; then
  xcrun simctl pbcopy "$udid" < Tests/UI/Fixtures/IdentityPaste.txt
fi
xcodebuild test -project Tests/UI/HMUITests.xcodeproj -scheme HMUITests -destination "id=$udid" \
  -parallel-testing-enabled NO -derivedDataPath "$work/tests" "$@"
