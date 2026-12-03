#!/bin/bash
# Real taps and scrolls against the Debug app in demo mode, on a headless simulator. No Simulator window needed.
# Usage: Tests/UI/run-ui.sh [simulator-udid] [-only-testing:HMUITests/HMUITests/<test>]
# The generated HMUITests.xcodeproj and the build folders stay out of git.
set -euo pipefail
cd "$(dirname "$0")/../.."
udid="${1:-$(xcrun simctl list devices available | sed -n 's/^ *iPhone[^(]*(\([0-9A-F-]\{36\}\)).*/\1/p' | tail -1)}"
[ $# -gt 0 ] && shift
work="${TMPDIR:-/tmp}/hermes-ui-tests"
xcodebuild -project App/HermesMobile.xcodeproj -scheme HermesMobile -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$work/app" build CODE_SIGNING_ALLOWED=NO \
  | grep -E "error:|BUILD (SUCCEEDED|FAILED)"
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" >/dev/null
xcrun simctl install "$udid" "$work/app/Build/Products/Debug-iphonesimulator/Hermes.app"
(cd Tests/UI && xcodegen generate >/dev/null)
xcodebuild test -project Tests/UI/HMUITests.xcodeproj -scheme HMUITests -destination "id=$udid" \
  -derivedDataPath "$work/tests" "$@" 2>&1 | grep -E "Test Case .*(passed|failed)|error:|TEST (SUCCEEDED|FAILED)"
