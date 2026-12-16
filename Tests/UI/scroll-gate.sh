#!/bin/bash
# The scroll gate: real touches on a long demo chat, measured inside the app by its DEBUG scroll probe.
# Usage: Tests/UI/scroll-gate.sh [udid] [--rev <git rev>] [--only a,b,c,d,e]
#   Prints one JSON object (Tests/UI/scroll_gate.py) and exits non-zero when any invariant's limit is broken.
#   --rev measures that revision's app instead of this tree's, built in a temporary worktree. A revision without
#   the probe (origin/main) first gets Tests/UI/scroll-probe.patch, which adds only DEBUG code and demo fixtures.
# Uses the one shared simulator (Tests/qa-sim.sh). See docs/scroll-gate.md for the scenarios and limits.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$(pwd)
udid=""; rev=""; only="a,b,c,d,e"
while [ $# -gt 0 ]; do
  case "$1" in
    --rev) rev="$2"; shift 2 ;;
    --only) only="$2"; shift 2 ;;
    *) udid="$1"; shift ;;
  esac
done
udid="${udid:-$(Tests/qa-sim.sh)}"
work="${TMPDIR:-/tmp}/hermes-scroll-gate-$udid"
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
    echo "scroll-gate: $rev has no probe; applied Tests/UI/scroll-probe.patch (DEBUG only)" >&2
  fi
fi
echo "scroll-gate: measuring $(git -C "$src" rev-parse --short HEAD)$([ -n "$rev" ] && echo " ($rev)") on $udid" >&2
log="$work/build-$tag.log"
if ! xcodebuild -project "$src/App/HermesMobile.xcodeproj" -scheme HermesMobile -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$work/app-$tag" build CODE_SIGNING_ALLOWED=NO \
    HERMES_BUNDLE_ID=com.example.hermesmobile >"$log" 2>&1; then
  grep -E "error:|BUILD FAILED" "$log" | head -20 >&2
  echo '{"pass": false, "broken": ["build"]}'
  exit 3
fi
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" >/dev/null
# Installing kills a copy of the app that another run is driving on this simulator: the SIGKILL that once ended
# scenario a mid-flick was another run's install, not memory (installcoordinationd in the simulator log).
if ! bash Tests/UI/sim-free.sh "$udid"; then
  echo '{"pass": false, "broken": ["simulator busy"]}'
  exit 4
fi
xcrun simctl install "$udid" "$work/app-$tag/Build/Products/Debug-iphonesimulator/Hermes.app"
(cd Tests/UI && xcodegen generate >/dev/null)
probe="$work/probe-$tag-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$probe"
tests=()
for s in ${only//,/ }; do
  case "$s" in
    a) tests+=("-only-testing:HMUITests/ScrollGateTests/testGateA_FlickThroughHistory") ;;
    b) tests+=("-only-testing:HMUITests/ScrollGateTests/testGateB_ParkedWhileStreaming") ;;
    c) tests+=("-only-testing:HMUITests/ScrollGateTests/testGateC_SlowDragWhileStreaming") ;;
    d) tests+=("-only-testing:HMUITests/ScrollGateTests/testGateD_FollowStream") ;;
    e) tests+=("-only-testing:HMUITests/ScrollGateTests/testGateE_BackgroundReturn") ;;
    *) echo "unknown scenario $s" >&2; exit 2 ;;
  esac
done
runner=()
if ! TEST_RUNNER_HM_SCROLL_GATE=1 TEST_RUNNER_HM_PROBE_DIR="$probe" TEST_RUNNER_HM_GATE_LONG="${HM_GATE_LONG:-600}" \
    xcodebuild test -project Tests/UI/HMUITests.xcodeproj -scheme HMUITests -destination "id=$udid" \
    -parallel-testing-enabled NO -derivedDataPath "$work/tests" "${tests[@]}" >"$probe/xcodebuild-test.log" 2>&1; then
  echo "scroll-gate: a scenario reported a failure, see $probe/xcodebuild-test.log" >&2
  runner=(--xctest-failed)
fi
echo "scroll-gate: frame logs in $probe" >&2
python3 Tests/UI/scroll_gate.py "$probe" --scenarios "$only" ${runner[@]+"${runner[@]}"}
