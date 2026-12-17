# shellcheck shell=bash disable=SC2016
# (SC2016: the single-quoted $names below are jq variables, not shell ones.)
# App Store Connect through asc: the app record, the version train, upload, processing, group, notes, status.
# Every call goes through asc_env (lib/common.sh): the key is a file path in the environment, never content.

# App Store version states after approval. A version in one of these takes no new builds (ITMS-90186).
APPROVED_STATES=" ACCEPTED PENDING_APPLE_RELEASE PENDING_DEVELOPER_RELEASE PROCESSING_FOR_DISTRIBUTION READY_FOR_DISTRIBUTION READY_FOR_SALE PREORDER_READY_FOR_SALE REPLACED_WITH_NEW_VERSION REMOVED_FROM_SALE DEVELOPER_REMOVED_FROM_SALE "

# app_resolve: P_APP_ID (the numeric App Store Connect app ID) from the bundle ID, unless config sets it.
app_resolve() {
  local json
  [ -n "$P_APP_ID" ] && return 0
  json=$(asc_env apps list --bundle-id "$P_BUNDLE_ID" --output json) || return 1
  P_APP_ID=$(printf '%s' "$json" | jqr --arg b "$P_BUNDLE_ID" '[.. | objects | select(.type? == "apps" and .attributes.bundleId? == $b) | .id][0] // empty')
  [ -n "$P_APP_ID" ]
}

# ver_le A B: true when version A <= version B (up to three numeric parts).
ver_le() {
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" = "$1" ]
}

# train_rows: "version<TAB>state" for every App Store version of the app.
train_rows() {
  local json
  json=$(asc_env versions list --app "$P_APP_ID" --platform IOS --paginate --output json) || return 1
  printf '%s' "$json" | jqr '.. | objects | select(.type? == "appStoreVersions" and has("attributes"))
    | [.attributes.versionString, (.attributes.appVersionState // .attributes.appStoreState // "")] | @tsv'
}

# train_verdict VERSION < rows: prints "open STATE", "new" or "closed APPROVED_VERSION". No network, so tests use it.
train_verdict() {
  local v=$1 vs st approved="" state=""
  while IFS=$'\t' read -r vs st; do
    [ -n "$vs" ] || continue
    case "$APPROVED_STATES" in
      *" $st "*) if [ -z "$approved" ] || ver_le "$approved" "$vs"; then approved=$vs; fi ;;
    esac
    if [ "$vs" = "$v" ]; then state=$st; fi
  done
  if [ -n "$approved" ] && ver_le "$v" "$approved"; then printf 'closed %s\n' "$approved"
  elif [ -n "$state" ]; then printf 'open %s\n' "$state"
  else printf 'new\n'; fi
}

# train_check VERSION: one line; fails when App Store Connect would refuse uploads of VERSION.
train_check() {
  local rows verdict
  rows=$(train_rows) || { line MISS "version train" "could not read App Store versions"; return 1; }
  verdict=$(printf '%s\n' "$rows" | train_verdict "$1")
  case "$verdict" in
    closed*) line MISS "version train" "$1 is closed: ${verdict#closed } is approved. Raise MARKETING_VERSION in Base.xcconfig (a PR), or pass --marketing-version for a TestFlight-only build"
      return 1 ;;
    open*) line OK "version train" "$1 is ${verdict#open }: an upload goes to TestFlight and leaves that submission alone" ;;
    *) line OK "version train" "$1 has no App Store version yet: uploads go to TestFlight" ;;
  esac
}

# group_info NAME: "id<TAB>hasAccessToAllBuilds" for the app's internal TestFlight group NAME.
group_info() {
  local json
  json=$(asc_env testflight groups list --app "$P_APP_ID" --internal --output json) || return 1
  printf '%s' "$json" | jqr --arg n "$1" '.. | objects | select(.type? == "betaGroups" and .attributes.name? == $n)
    | [.id, (.attributes.hasAccessToAllBuilds // false | tostring)] | @tsv' | head -1
}

# wait_processed SELECTOR...: asc builds wait, retried while a fresh upload is not visible yet (a quick failure),
# so a slow first minute after the upload does not end the run. Processing itself may take up to an hour.
wait_processed() {
  local try started
  for try in 1 2 3 4 5 6; do
    started=$(date +%s)
    run asc_env builds wait "$@" --timeout 60m --poll-interval 30s --fail-on-invalid --output json && return 0
    [ "$DRY_RUN" = 1 ] && return 0
    [ $(( $(date +%s) - started )) -lt 90 ] || return 1 # it waited and still failed: a real failure
    say "  not visible yet (try $try of 6); asking again in a minute"
    sleep "${HMTF_RETRY_SLEEP:-60}"
  done
  return 1
}

# publish_steps: upload, wait, group, notes and the local record. Never submits for review.
publish_steps() {
  local app=${P_APP_ID:-<app-id>} ipa=${IPA:-$WORK_DIR/export/Hermes.ipa} sel ginfo tab=$'\t'
  sel=(--app "$app" --build-number "$BUILD" --platform IOS --version "$VERSION")
  say "9. Upload (TestFlight only: no App Review, no store version)"
  run asc_env builds upload --app "$app" --ipa "$ipa" --if-exists skip --verify-timeout 2m --output json || return 1
  say "10. Wait until App Store Connect has processed it"
  wait_processed "${sel[@]}" || return 1
  say "11. Internal group '${P_GROUP:-unset}'"
  if [ -z "$P_GROUP" ]; then say "  no ${P_PREFIX}_GROUP in config: skipped"
  elif [ "$DRY_RUN" = 1 ]; then run asc_env builds add-groups "${sel[@]}" --group "$P_GROUP" --output json
  else
    ginfo=$(group_info "$P_GROUP") || ginfo=""
    case "$ginfo" in
      '') warn "no internal group named '$P_GROUP'; run bootstrap"; return 1 ;;
      *"${tab}true") say "  '$P_GROUP' gets every build by itself" ;;
      *) run asc_env builds add-groups "${sel[@]}" --group "${ginfo%%"$tab"*}" --output json || return 1 ;;
    esac
  fi
  say "12. What to Test"
  printf '%s\n' "${NOTES:-}" | sed 's/^/    /'
  run asc_env builds test-notes create "${sel[@]}" --locale "$P_LOCALE" --whats-new "${NOTES:-}" --output json ||
    run asc_env builds test-notes update "${sel[@]}" --locale "$P_LOCALE" --whats-new "${NOTES:-}" --output json ||
    warn "What to Test was not set; the build is still in TestFlight"
  say "13. Record"
  say "  state: $HMTF_STATE gets $PROFILE = $VERSION ($BUILD) from ${REF:-origin/main}"
  if [ "$P_NUMBERING" = shared ]; then
    run git -C "$REPO" tag -a "build-$BUILD" -m "TestFlight build $BUILD ($VERSION), uploaded from this Mac" "${SHA:-<sha>}" ||
      warn "could not tag build-$BUILD"
  fi
}

# build_state_line: processing state of the shipped build, for the summary.
build_state_line() {
  local json
  json=$(asc_env builds info --app "$P_APP_ID" --build-number "$BUILD" --platform IOS --version "$VERSION" --output json 2>/dev/null) || json=""
  printf '%s' "$json" | jqr '[.. | objects | select(has("processingState")) | .processingState][0] // "unknown"'
}

next_step_line() {
  if [ "$P_NUMBERING" = shared ]; then
    printf 'git push origin build-%s, and a PR that sets CURRENT_PROJECT_VERSION = %s in Base.xcconfig' "$BUILD" "$BUILD"
  else
    printf 'nothing: the next ship takes %s or above' $((BUILD + 1))
  fi
}

cmd_status() {
  local json last
  say "Profile $PROFILE: $P_BUNDLE_ID, team ${P_TEAM_ID:-unset}"
  last=$(state_get "$PROFILE" build)
  if [ -n "$last" ]; then
    say "Last ship from this Mac: $(state_get "$PROFILE" version) ($last), $(state_get "$PROFILE" ref) at $(state_get "$PROFILE" sha | cut -c1-10), $(state_get "$PROFILE" at)"
  else say "No ship from this Mac yet."; fi
  if is_manual; then
    say "App Store version on sale: $(store_live 2>/dev/null || printf 'unknown (lookup failed)')"
    say "Manual signing has no API key, so processing and TestFlight state are not readable here. Look in the"
    say "TestFlight app on the phone, or App Store Connect > Apps > Prometheus > TestFlight."
    return 0
  fi
  have_key || { say "No API key for $PROFILE: App Store Connect not asked. Run: hm-testflight check --profile $PROFILE"; return 1; }
  app_resolve || die "no App Store Connect app for $P_BUNDLE_ID"
  json=$(asc_env builds list --app "$P_APP_ID" --sort -uploadedDate --limit 8 --include buildBetaDetail,preReleaseVersion --output json) ||
    die "could not list builds"
  if [ "$(printf '%s' "$json" | jqr '[.. | objects | select(.type? == "builds")] | length')" = 0 ]; then
    say "No builds in App Store Connect yet."; return 0
  fi
  printf 'version\tbuild\tprocessing\tinternal\texternal\tuploaded\n'
  printf '%s' "$json" | jqr '(.included // []) as $inc | .data[] | . as $b
    | ([$inc[] | select(.type == "buildBetaDetails" and .id == $b.relationships.buildBetaDetail.data.id)][0].attributes // {}) as $d
    | ([$inc[] | select(.type == "preReleaseVersions" and .id == $b.relationships.preReleaseVersion.data.id)][0].attributes.version // "?") as $v
    | [$v, $b.attributes.version, $b.attributes.processingState, ($d.internalBuildState // "-"), ($d.externalBuildState // "-"),
       ($b.attributes.uploadedDate // "-")] | @tsv' | grep . ||
    asc_env builds list --app "$P_APP_ID" --sort -uploadedDate --limit 8 --output table
}
