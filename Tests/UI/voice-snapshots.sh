#!/bin/bash
# Render the voice bar in every state (light, dark, 375 and 440 pt, plus the largest text sizes) to PNGs.
# Builds for Mac Catalyst and runs on this Mac, so it needs no simulator.
# Usage: Tests/UI/voice-snapshots.sh [output-dir]   (default: $TMPDIR/voice-snapshots)
set -euo pipefail
cd "$(dirname "$0")/../.."
dest="${1:-${TMPDIR:-/tmp}/voice-snapshots}"
mkdir -p "$dest"
dest="$(cd "$dest" && pwd)"
work=$(mktemp -d "${TMPDIR:-/tmp}/hermes-voice-render.XXXXXX")
trap 'rm -rf "$work"' EXIT
# The same model sources as Tests/run-swift.sh, the voice core with the vendored ZoneCore slice, and the views the bar uses.
lib=(App/PushShared/NotificationActions.swift App/AgentShared/AgentSurfaces.swift App/Sources/{AIConsent,API,AppModel,InboxCache,ChatModel,KawaiiFilter,Management,ManagementAPI,Models,Projects,StatusModel,ContextBreakdown,RecentModels,StreamRecovery,Workspaces,MediaStaging,ReplyNotifier,Changelog,SentPreviews,DemoServer,DraftMirror,ChatLanding,ScrollDiagnostics,PasteEdit,BackgroundUploads,MediaFormats,PhotoExtras,SharedInbox,ShareIntake}.swift)
voice=(App/Sources/Voice/*.swift App/Packages/ZoneCoreVoice/Sources/ZoneCoreVoice/*.swift)
views=(App/Sources/{PushRegistration,RelayRegistration}.swift App/PushShared/RelayDeviceKey.swift App/Sources/Views/{Thermocline,GodfireMark,DesignSystem,PrometheusIcons,PixelSprites,ChatMedia,VoiceBar,VoiceBarParts}.swift)
sdk=$(xcrun --sdk macosx --show-sdk-path)
xcrun -sdk macosx swiftc -parse-as-library -target arm64-apple-ios17.0-macabi \
  -Fsystem "$sdk/System/iOSSupport/System/Library/Frameworks" -L "$sdk/System/iOSSupport/usr/lib" \
  "${lib[@]}" "${voice[@]}" "${views[@]}" Tests/VoiceBarSnapshots.swift -o "$work/VoiceBarSnapshots"
"$work/VoiceBarSnapshots" "$dest"
echo "Snapshots in $dest"
