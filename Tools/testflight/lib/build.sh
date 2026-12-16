# shellcheck shell=bash
# The build: export the ref into a scratch tree, write its signing settings, archive, check, export.

# The four signed bundles, relative to the folder that holds Hermes.app, and their bundle ID suffixes.
HMTF_BUNDLES="Hermes.app: Hermes.app/PlugIns/PrometheusShare.appex:.share Hermes.app/PlugIns/PrometheusNotification.appex:.notification Hermes.app/PlugIns/PrometheusWidgets.appex:.widgets"

# src_export SHA DIR: exactly the tree of SHA (git archive: no untracked, ignored or local files).
# A DIR that already holds SHA is reused; one that holds anything else is refused.
src_export() {
  local sha=$1 dir=$2 stamp=$2/.hm-testflight-sha
  if [ -f "$stamp" ]; then
    [ "$(cat "$stamp")" = "$sha" ] || die "$dir holds another commit; pick a fresh --work folder"
    return 0
  fi
  [ ! -e "$dir" ] || [ -z "$(ls -A "$dir")" ] || die "$dir is not empty; pick a fresh --work folder"
  mkdir -p "$dir"
  if ! git -C "$REPO" archive --format=tar "$sha" | tar -x -C "$dir"; then die "could not export $sha"; fi
  printf '%s\n' "$sha" > "$stamp"
}

# signing_xcconfig BUILD: the build's own App/Config/Signing.xcconfig. Base.xcconfig includes it last,
# so these lines win. His real Signing.xcconfig is never read or written here.
signing_xcconfig() {
  printf '// Written by Tools/testflight/ship.sh for one build (profile %s). Not his Signing.xcconfig.\n' "$PROFILE"
  printf 'DEVELOPMENT_TEAM = %s\nHERMES_BUNDLE_ID = %s\nCURRENT_PROJECT_VERSION = %s\n' "$P_TEAM_ID" "$P_BUNDLE_ID" "$1"
  if [ -n "${MARKETING_OVERRIDE:-}" ]; then printf 'MARKETING_VERSION = %s\n' "$MARKETING_OVERRIDE"; fi
  if [ "$P_RELAY_HOST" != keep ]; then printf 'PROMETHEUS_RELAY_HOST = %s\n' "$P_RELAY_HOST"; fi
}

# key_flags: the xcodebuild flags that let it talk to the developer portal with the profile's API key.
key_flags() {
  KEY_FLAGS=(-allowProvisioningUpdates -authenticationKeyPath "${P_KEY_PATH:-<key-path>}"
    -authenticationKeyID "${P_KEY_ID:-<key-id>}" -authenticationKeyIssuerID "${P_ISSUER_ID:-<issuer-id>}")
}

# xcb LOG CMD...: runs xcodebuild with its real exit status; shows the errors and the log path on failure.
xcb() {
  local log=$1 rc=0; shift
  show_cmd "$@"
  [ "$DRY_RUN" = 1 ] && return 0
  "$@" > "$log" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    grep -E '(error|fatal)[: ]' "$log" | sort -u | tail -n 15 >&2
    if grep -q errSecInternalComponent "$log"; then warn "codesign could not reach the key: is the Mac locked?"; fi
    if grep -q 'No Accounts' "$log"; then warn "xcodebuild wanted an Xcode account: the API key flags were not used"; fi
    warn "xcodebuild failed (exit $rc). Full log: $log"
  fi
  return "$rc"
}

# archive_build ARCHIVE UNSIGNED: a Release archive for any iPhone from the scratch tree.
archive_build() {
  local archive=$1 unsigned=$2 log=$WORK_DIR/logs/archive.log
  local -a cmd=(xcodebuild -project "$SRC_DIR/App/HermesMobile.xcodeproj" -scheme HermesMobile
    -configuration Release -destination generic/platform=iOS -archivePath "$archive"
    -derivedDataPath "$WORK_DIR/DerivedData")
  if [ "$unsigned" = 1 ]; then
    cmd+=(CODE_SIGNING_ALLOWED=NO)
  else
    key_flags; cmd+=("${KEY_FLAGS[@]}")
  fi
  cmd+=(archive)
  [ "$DRY_RUN" = 1 ] || mkdir -p "$WORK_DIR/logs"
  if xcb "$log" "${cmd[@]}"; then return 0; fi
  # A first -allowProvisioningUpdates build can lose a profile Xcode swaps in mid-build. Once more fixes it.
  if [ "$unsigned" != 1 ] && grep -q 'unable to read input file.*mobileprovision' "$log"; then
    say "Xcode replaced a profile mid-build; archiving once more."
    xcb "$log" "${cmd[@]}" && return 0
  fi
  return 1
}

export_options() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>export</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$P_TEAM_ID</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
EOF
}

# ipa_export ARCHIVE: signs for App Store Connect (cloud-managed distribution certificate) into WORK_DIR/export.
ipa_export() {
  local plist=$WORK_DIR/ExportOptions.plist
  say "  # ExportOptions.plist: app-store-connect, destination export, automatic signing, team $P_TEAM_ID"
  [ "$DRY_RUN" = 1 ] || export_options > "$plist"
  key_flags
  xcb "$WORK_DIR/logs/export.log" xcodebuild -exportArchive -archivePath "$1" -exportPath "$WORK_DIR/export" \
    -exportOptionsPlist "$plist" "${KEY_FLAGS[@]}"
}

pb() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null; }

# ent_has FILE KEY VALUE: true when the array entitlement KEY in FILE holds VALUE (or ends with it, for *VALUE).
ent_has() {
  local item
  while IFS= read -r item; do
    item=${item#"${item%%[![:space:]]*}"}
    case "$3" in \**) case "$item" in *"${3#\*}") return 0 ;; esac ;; *) [ "$item" = "$3" ] && return 0 ;; esac
  done <<EOF
$(pb "$1" "$2")
EOF
  return 1
}

# signed_checks BUNDLE SUFFIX MODE: team, entitlements and (MODE ipa) the App Store profile of one bundle.
signed_checks() {
  local bundle=$1 suffix=$2 mode=$3 name ent prof team exp now group=group.$P_BUNDLE_ID bad=""
  name=$(basename "$bundle")
  ent=$WORK_DIR/check/$name.entitlements.plist; prof=$WORK_DIR/check/$name.profile.plist
  mkdir -p "$WORK_DIR/check"
  codesign --verify --strict "$bundle" 2>/dev/null || bad="$bad signature"
  codesign -d --entitlements - --xml "$bundle" > "$ent" 2>/dev/null || bad="$bad entitlements"
  team=$(pb "$ent" com.apple.developer.team-identifier)
  [ "$team" = "$P_TEAM_ID" ] || bad="$bad team=$team"
  case "$suffix" in
    '') [ "$mode" != ipa ] || [ "$(pb "$ent" aps-environment)" = production ] || bad="$bad aps-environment"
        [ "$(pb "$ent" com.apple.developer.usernotifications.time-sensitive)" = true ] || bad="$bad time-sensitive"
        ent_has "$ent" keychain-access-groups "*.$P_BUNDLE_ID.push" || bad="$bad keychain-group" ;;
    .notification) ent_has "$ent" keychain-access-groups "*.$P_BUNDLE_ID.push" || bad="$bad keychain-group" ;;
  esac
  case "$suffix" in ''|.share|.widgets) ent_has "$ent" com.apple.security.application-groups "$group" || bad="$bad app-group" ;; esac
  if [ "$mode" = ipa ]; then
    security cms -D -i "$bundle/embedded.mobileprovision" > "$prof" 2>/dev/null || bad="$bad profile"
    [ "$(pb "$prof" TeamIdentifier:0)" = "$P_TEAM_ID" ] || bad="$bad profile-team"
    pb "$prof" ProvisionedDevices >/dev/null && bad="$bad profile-has-devices"
    [ "$(pb "$prof" Entitlements:get-task-allow)" = false ] || bad="$bad profile-get-task-allow"
    exp=$(plutil -extract ExpirationDate raw -o - "$prof" 2>/dev/null); now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    [ -n "$exp" ] && [[ "$exp" > "$now" ]] || bad="$bad profile-expired($exp)"
  fi
  printf '%s' "$bad"
}

# verify_bundles ROOT MODE: ROOT holds Hermes.app. MODE: unsigned (IDs, versions), archive (+ team and
# entitlements), ipa (+ App Store profile: team, no devices, no get-task-allow, not expired).
verify_bundles() {
  local root=$1 mode=$2 entry rel suffix plist id ver short bad fails=0
  for entry in $HMTF_BUNDLES; do
    rel=${entry%%:*}; suffix=${entry#*:}; plist=$root/$rel/Info.plist
    if [ ! -f "$plist" ]; then line MISS "${rel##*/}" "not in the build"; fails=$((fails + 1)); continue; fi
    id=$(plutil -extract CFBundleIdentifier raw -o - "$plist"); ver=$(plutil -extract CFBundleVersion raw -o - "$plist")
    short=$(plutil -extract CFBundleShortVersionString raw -o - "$plist"); bad=""
    [ "$id" = "$P_BUNDLE_ID$suffix" ] || bad="$bad id=$id"
    [ "$ver" = "$BUILD" ] || bad="$bad build=$ver"
    [ "$short" = "$VERSION" ] || bad="$bad version=$short"
    if [ "$mode" != unsigned ]; then bad="$bad$(signed_checks "$root/$rel" "$suffix" "$mode")"; fi
    if [ -n "$bad" ]; then line MISS "${rel##*/}" "wrong:$bad"; fails=$((fails + 1))
    else line OK "${rel##*/}" "$id $short ($ver)"; fi
  done
  [ "$fails" -eq 0 ]
}
