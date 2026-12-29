#!/bin/bash
# Build and run every Swift suite. The suites are plain executables that link the app's model sources,
# so they need no Xcode test target. Usage: Tests/run-swift.sh [booted-simulator-udid]
# HM_SWIFT_SUITE=Name runs one suite; HM_SWIFT_REPEAT=N reruns it N more times, stopping at the first failure.
# Without a simulator the media-import suite, which needs UIKit, is skipped and reported.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d "${TMPDIR:-/tmp}/hermes-swift-suites.XXXXXX")
trap 'rm -rf "$out"' EXIT
export CFFIXED_USER_HOME="$out/test-home"
mkdir -p "$CFFIXED_USER_HOME"
lib=(App/PushShared/NotificationActions.swift App/AgentShared/AgentSurfaces.swift App/Sources/{AIConsent,API,AppModel,BotIdentity,InboxCache,ChatModel,KawaiiFilter,Management,ManagementAPI,Models,Projects,StatusModel,ContextBreakdown,RecentModels,StreamRecovery,Workspaces,MediaStaging,ReplyNotifier,Changelog,SentPreviews,DemoBotIdentity,DemoServer,DraftMirror,ChatLanding,ScrollDiagnostics,PasteEdit,BackgroundUploads,MediaFormats,PhotoExtras,SharedInbox,ShareIntake,InlineAudio}.swift App/Sources/Voice/{VoiceAPI,VoiceDemoBridge}.swift)
# Voice, Standby and Wake suites also link the host-testable voice core and the vendored ZoneCore slice. Device-only
# voice code (audio engine, FluidAudio) lives in App/Sources/Voice/Device and is not compiled here.
voice=()
for file in App/Sources/Voice/*.swift App/Packages/ZoneCoreVoice/Sources/ZoneCoreVoice/*.swift; do
  [[ " ${lib[*]} " == *" $file "* ]] || voice+=("$file")
done
suite_filter=${HM_SWIFT_SUITE:-}
if [[ -n "$suite_filter" && ( ! "$suite_filter" =~ ^[A-Za-z0-9]+$ || ! -f "Tests/${suite_filter}Tests.swift" ) ]]; then
  echo "Unknown Swift suite: $suite_filter" >&2
  exit 2
fi
if [[ "$suite_filter" == MediaImport || "$suite_filter" == PixelSprites ]] && [[ -z "${1:-}" ]]; then
  echo "$suite_filter requires a booted simulator UDID" >&2
  exit 2
fi
for source in Tests/*Tests.swift; do
  suite=$(basename "$source" Tests.swift)
  [[ -z "$suite_filter" || "$suite_filter" == "$suite" ]] || continue
  [[ "$suite" == MediaImport || "$suite" == PixelSprites ]] && continue
  extra=()
  case "$suite" in Voice*|Standby*|Wake*) extra=("${voice[@]}" Tests/VoiceFakes.swift) ;; esac
  if [[ "$suite" == StandbyDriver ]]; then  # the driver's own text behind the suite, which brings a stand-in for iOS
    awk '/^private final class StandbyForeground/ { on = 1 } /^private extension StandbyPort/ { exit } on' \
      App/Sources/Voice/Device/StandbyEngine.swift | cat "$source" - > "$out/StandbyDriverTests.swift"
    source=$out/StandbyDriverTests.swift
    if grep -q '^struct StandbyResumePlan' App/Sources/Voice/StandbyRecipe.swift; then extra+=(-D HM_RESUME_PLAN); fi
  fi
  swiftc -parse-as-library -D HM_VOICE_DEMO "${lib[@]}" ${extra[@]+"${extra[@]}"} "$source" -o "$out/$suite"
  if [[ "$suite" == ComposerDraft ]]; then "$out/$suite" --write; fi
  "$out/$suite"
  # HM_SWIFT_REPEAT=N reruns the built binary N more times (no recompile) and stops at the first failure.
  for ((i = 1; i <= ${HM_SWIFT_REPEAT:-0}; i++)); do
    "$out/$suite" || { echo "$suite failed on repeat $i of ${HM_SWIFT_REPEAT}" >&2; exit 1; }
  done
done
if [ -n "${1:-}" ]; then
  if [[ -z "$suite_filter" || "$suite_filter" == MediaImport ]]; then
    xcrun -sdk iphonesimulator swiftc -parse-as-library -target arm64-apple-ios17.0-simulator \
      "${lib[@]}" App/Sources/PushRegistration.swift App/Sources/RelayRegistration.swift App/PushShared/RelayDeviceKey.swift App/Sources/Views/Thermocline.swift App/Sources/Views/GodfireMark.swift App/Sources/Views/DesignSystem.swift App/Sources/Views/PrometheusIcons.swift \
      App/Sources/Views/PixelSprites.swift App/Sources/Views/ChatMedia.swift Tests/MediaImportTests.swift -o "$out/MediaImport"
    env -u CFFIXED_USER_HOME SIMCTL_CHILD_HM_FIXTURES="$PWD/Tests/fixtures/iphone" xcrun simctl spawn "$1" "$out/MediaImport"
  fi
  if [[ -z "$suite_filter" || "$suite_filter" == PixelSprites ]]; then
    xcrun -sdk iphonesimulator swiftc -parse-as-library -target arm64-apple-ios17.0-simulator \
      "${lib[@]}" App/Sources/PushRegistration.swift App/Sources/RelayRegistration.swift App/PushShared/RelayDeviceKey.swift App/Sources/Views/Thermocline.swift App/Sources/Views/GodfireMark.swift App/Sources/Views/DesignSystem.swift App/Sources/Views/PrometheusIcons.swift \
      App/Sources/Views/PixelSprites.swift App/Sources/Views/ChatMedia.swift Tests/PixelSpritesTests.swift -o "$out/PixelSprites"
    env -u CFFIXED_USER_HOME xcrun simctl spawn "$1" "$out/PixelSprites"
  fi
elif [[ -z "$suite_filter" ]]; then
  echo "SKIPPED MediaImport and PixelSprites: pass a booted simulator UDID to run them"
fi
echo "${suite_filter:-All Swift suites} passed"
