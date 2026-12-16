#!/bin/bash
# Row state: rows keep their own state (an expanded tool list, a loaded photo, a half-answered question) when the set
# of rows changes and when they scroll away and back. Runs HMUIRowStateTests against this tree's Debug app, or
# against another revision's app, on the one shared simulator.
# Usage: Tests/UI/row-state.sh [udid] [--rev <git rev> | --app <Hermes.app>] [-only-testing:HMUITests/HMUIRowStateTests/<test>]
#   --rev builds that revision in a temporary worktree. A revision without the scroll probe first gets
#   Tests/UI/scroll-probe.patch, and one without the row-state hooks gets Tests/UI/row-state-probe.patch. Both add
#   DEBUG code and demo fixtures only, never a behavior change.
#   --app installs a Debug simulator build made earlier (com.example.hermesmobile) and skips the build.
# Exit codes: 0 all passed, 65 a test failed (xcodebuild), 3 build failed, 4 another run drives the simulator.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$(pwd)
udid=""; rev=""; app=""; only=()
while [ $# -gt 0 ]; do
  case "$1" in
    --rev) rev="$2"; shift 2 ;;
    --app) app="$2"; shift 2 ;;
    -only-testing:*) only+=("$1"); shift ;;
    *) udid="$1"; shift ;;
  esac
done
udid="${udid:-$(Tests/qa-sim.sh)}"
[ ${#only[@]} -gt 0 ] || only=("-only-testing:HMUITests/HMUIRowStateTests")
work="${TMPDIR:-/tmp}/hermes-row-state-$udid"
mkdir -p "$work"
src="$root"
tag="head"
cleanup() {
  if [ -n "$rev" ] && [ -d "$work/src" ]; then git -C "$root" worktree remove --force "$work/src" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT
if [ -n "$rev" ]; then
  git -C "$root" worktree remove --force "$work/src" >/dev/null 2>&1 || true
  git -C "$root" worktree add --detach "$work/src" "$rev" >/dev/null 2>&1
  src="$work/src"
  tag="rev"
  if [ ! -f "$src/App/Sources/Views/ScrollProbe.swift" ]; then
    git -C "$src" apply "$root/Tests/UI/scroll-probe.patch"
    echo "row-state: $rev has no probe; applied Tests/UI/scroll-probe.patch (DEBUG only)" >&2
  fi
  if ! grep -q "HMDemoCueDir" "$src/App/Sources/DemoServer.swift"; then
    git -C "$src" apply "$root/Tests/UI/row-state-probe.patch"
    echo "row-state: $rev has no row-state hooks; applied Tests/UI/row-state-probe.patch (DEBUG only)" >&2
  fi
fi
echo "row-state: testing $(git -C "$src" rev-parse --short HEAD)$([ -n "$rev" ] && echo " ($rev)") on $udid" >&2
log="$work/build-$tag.log"
if [ -n "$app" ]; then
  echo "row-state: installing $app instead of building" >&2
elif ! xcodebuild -project "$src/App/HermesMobile.xcodeproj" -scheme HermesMobile -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$work/app-$tag" build CODE_SIGNING_ALLOWED=NO \
    HERMES_BUNDLE_ID=com.example.hermesmobile >"$log" 2>&1; then
  grep -E "error:|BUILD FAILED" "$log" | head -20 >&2
  exit 3
fi
app="${app:-$work/app-$tag/Build/Products/Debug-iphonesimulator/Hermes.app}"
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" >/dev/null
# Installing kills a copy of the app that another run is driving on this simulator.
bash Tests/UI/sim-free.sh "$udid" || exit 4
xcrun simctl install "$udid" "$app"
(cd Tests/UI && xcodegen generate >/dev/null)
out="$work/test-$tag-$(date +%Y%m%d-%H%M%S).log"
status=0
xcodebuild test -project Tests/UI/HMUITests.xcodeproj -scheme HMUITests -destination "id=$udid" \
  -parallel-testing-enabled NO -derivedDataPath "$work/tests" "${only[@]}" >"$out" 2>&1 || status=$?
grep -E "HMRowState|error: -\[|Test Case .*(passed|failed)|\*\* TEST" "$out" >&2 || true
echo "row-state: log in $out, exit $status" >&2
exit "$status"
