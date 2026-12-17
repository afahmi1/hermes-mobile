# shellcheck shell=bash disable=SC2016
# (SC2016: the single-quoted $names below are jq variables, not shell ones.)
# check: read-only preflight, one line per requirement. bootstrap: one-time App Store Connect setup.

# key_file_check: OK only for a private, PEM-shaped key file. Reads one header line; never prints the key.
key_file_check() {
  local path=$P_KEY_PATH mode owner dmode
  if [ -z "$P_KEY_ID" ]; then line MISS "API key file" "set ${P_PREFIX}_KEY_ID first; the file is $HMTF_KEY_DIR/AuthKey_<KEYID>.p8"; return; fi
  if [ ! -f "$path" ]; then line MISS "API key file" "no file at $path: save the downloaded AuthKey_$P_KEY_ID.p8 there"; return; fi
  mode=$(file_mode "$path"); owner=$(file_owner "$path"); dmode=$(file_mode "$(dirname "$path")")
  if [ "$owner" != "$(id -un)" ]; then line MISS "API key file" "owned by $owner: chown $(id -un) $path"
  elif [ "$mode" != 600 ] && [ "$mode" != 400 ]; then line MISS "API key file" "mode $mode: chmod 600 $path"
  elif [ "$(head -n 1 "$path" | tr -d '\r')" != "-----BEGIN PRIVATE KEY-----" ]; then line MISS "API key file" "not a .p8 private key: $path"
  else line OK "API key file" "$path (mode $mode, folder ${dmode:-?})"; fi
}

local_checks() {
  local ref=$1 ver sha fetched age mode src
  ver=$(xcodebuild -version 2>/dev/null | awk 'NR==1 {print $2}')
  case "${ver%%.*}" in
    ''|*[!0-9]*) line MISS Xcode "xcodebuild not found" ;;
    *) if [ "${ver%%.*}" -ge 26 ]; then line OK Xcode "$ver"; else line MISS Xcode "$ver: uploads need Xcode 26 or later"; fi ;;
  esac
  if mac_locked; then line MISS "Mac unlocked" "the screen is locked; ship needs it unlocked (codesign uses the keychain)"
  else line OK "Mac unlocked" "yes"; fi
  if [ -f "$HMTF_CONFIG" ]; then
    mode=$(file_mode "$HMTF_CONFIG")
    if [ "$mode" = 600 ]; then line OK "config file" "$HMTF_CONFIG"; else line MISS "config file" "mode $mode: chmod 600 $HMTF_CONFIG"; fi
  else line MISS "config file" "missing: cp Tools/testflight/config.env.example $HMTF_CONFIG; chmod 600 it"; fi
  if [ -n "$P_TEAM_ID" ]; then line OK "team ID" "$P_TEAM_ID"; else line MISS "team ID" "set ${P_PREFIX}_TEAM_ID"; fi
  if [ -n "$P_BUNDLE_ID" ]; then line OK "bundle ID" "$P_BUNDLE_ID (+ .share .notification .widgets)"
  else line MISS "bundle ID" "set ${P_PREFIX}_BUNDLE_ID"; fi
  if is_manual; then
    line OK "signing" "manual: distribution certificate and App Store profiles on this Mac, no API key"
  else
    key_checks
  fi
  sha=$(git -C "$REPO" rev-parse --verify --quiet "$ref^{commit}" 2>/dev/null || true)
  fetched=$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)/FETCH_HEAD
  if [ -f "$fetched" ]; then age="last fetch $(( ($(date +%s) - $(stat -f %m "$fetched")) / 60 )) min ago"; else age="never fetched"; fi
  if [ -n "$sha" ]; then
    line OK "ref" "$ref = ${sha:0:10}, $(xcconfig_at "$sha" MARKETING_VERSION) ($(xcconfig_at "$sha" CURRENT_PROJECT_VERSION)); $age (ship fetches)"
    if is_manual; then src="tags, branch tips and the last ship here; ship fetches first"; else src="App Store Connect can raise it"; fi
    line INFO "next build" "$(bn_choose "$P_NUMBERING" "$(xcconfig_at "$sha" CURRENT_PROJECT_VERSION)" "$(bn_repo_max "$sha")" "" "$(state_get "$PROFILE" build)") or higher ($P_NUMBERING numbering; $src)"
  else line MISS "ref" "$ref is not here: git -C $REPO fetch origin"; fi
}

# key_checks: the API key lines (cloud signing).
key_checks() {
  if [ -n "$P_KEY_ID" ]; then line OK "API key ID" "set ($P_KEY_TYPE key)"
  else line MISS "API key ID" "set ${P_PREFIX}_KEY_ID (App Store Connect > Users and Access > Integrations)"; fi
  if [ "$P_KEY_TYPE" = individual ]; then line MISS "API key type" "individual keys cannot sign (no provisioning, no issuer ID): use a team key"
  elif [ -n "$P_ISSUER_ID" ]; then line OK "issuer ID" "set"
  else line MISS "issuer ID" "set ${P_PREFIX}_ISSUER_ID (shown above the team keys list)"; fi
  key_file_check
  if [ -n "$P_TESTER_EMAIL" ]; then line OK "tester email" "$P_TESTER_EMAIL"; else line MISS "tester email" "set ${P_PREFIX}_TESTER_EMAIL (your Apple ID)"; fi
  if [ -n "$P_GROUP" ]; then line OK "tester group" "$P_GROUP"; else line MISS "tester group" "set ${P_PREFIX}_GROUP (an internal TestFlight group)"; fi
  if command -v asc >/dev/null; then line OK "asc" "$(asc version 2>/dev/null | awk '{print $1}')"
  else line MISS "asc" "brew install asc"; fi
}

# ids_report: one line per signed bundle's App ID and its capabilities. Read-only. Fails when one is missing,
# because the first signed archive would then register it (on the zayd profile, on Zayd's team).
ids_report() {
  local json caps id rid seed suffix missing=0 want
  for suffix in "" .share .notification .widgets; do
    id=$P_BUNDLE_ID$suffix
    json=$(asc_env bundle-ids list --identifier "$id" --output json 2>/dev/null) ||
      { line MISS "identifiers" "this key cannot read identifiers: it needs the Admin role"; return 1; }
    rid=$(printf '%s' "$json" | jqr --arg id "$id" '[.. | objects | select(.type? == "bundleIds" and .attributes.identifier? == $id) | .id][0] // empty')
    if [ -z "$rid" ]; then line MISS "id $id" "not registered: bootstrap (or the first signed archive) registers it"; missing=1; continue; fi
    if [ -z "$suffix" ]; then
      seed=$(printf '%s' "$json" | jqr --arg id "$id" '[.. | objects | select(.type? == "bundleIds" and .attributes.identifier? == $id) | .attributes.seedId][0] // empty')
      if [ "$seed" = "$P_TEAM_ID" ]; then line OK "key team" "$P_TEAM_ID (App ID prefix of $id)"
      else line MISS "key team" "App ID prefix is '${seed:-?}', profile says $P_TEAM_ID"; missing=1; fi
    fi
    caps=$(asc_env bundle-ids capabilities list --bundle "$rid" --paginate --output json 2>/dev/null |
      jqr '[.. | objects | select(.type? == "bundleIdCapabilities" and has("attributes")) | .attributes.capabilityType] | unique | join(",")')
    case "$suffix" in '') want="PUSH_NOTIFICATIONS APP_GROUPS" ;; .notification) want="" ;; *) want=APP_GROUPS ;; esac
    # shellcheck disable=SC2086 # $want is a list of words
    if has_caps "$caps" $want; then line OK "id $id" "${caps:-no capabilities needed}"
    else line MISS "id $id" "has '${caps}'; needs $want"; missing=1; fi
  done
  line INFO "app group" "group.$P_BUNDLE_ID: not in Apple's public API; Xcode registers it and the IPA check proves it"
  [ "$missing" = 0 ]
}

# has_caps HAVE WANT...: true when the comma list HAVE holds every WANT.
has_caps() {
  local have=",$1," cap; shift
  for cap in "$@"; do case "$have" in *,"$cap",*) ;; *) return 1 ;; esac; done
}

# remote_checks REF: everything that needs App Store Connect. Read-only (ASC_READ_ONLY makes asc refuse writes).
remote_checks() {
  local ref=$1 gi tid sha
  export ASC_READ_ONLY=1
  if ! app_resolve; then line MISS "app record" "no app for $P_BUNDLE_ID that this key can see (wrong team, or create it)"; return; fi
  line OK "app record" "$P_BUNDLE_ID is app $P_APP_ID"
  ids_report || true
  gi=$(group_info "$P_GROUP" 2>/dev/null || true)
  if [ -z "$gi" ]; then
    line MISS "tester group" "no internal group '${P_GROUP:-unset}'. Internal groups: $(asc_env testflight groups list \
      --app "$P_APP_ID" --internal --output json 2>/dev/null | jqr '[.. | objects | select(.type? == "betaGroups") | .attributes.name?] | join(", ")')"
  else
    tid=$(asc_env testflight testers list --app "$P_APP_ID" --group "${gi%%$'\t'*}" --email "$P_TESTER_EMAIL" --output json 2>/dev/null |
      jqr '[.. | objects | select(.type? == "betaTesters" and has("attributes")) | .id][0] // empty')
    if [ -n "$tid" ]; then line OK "tester group" "'$P_GROUP' has $P_TESTER_EMAIL"
    else line MISS "tester group" "'$P_GROUP' does not have $P_TESTER_EMAIL: bootstrap adds it"; fi
  fi
  sha=$(git -C "$REPO" rev-parse --verify --quiet "$ref^{commit}" 2>/dev/null || true)
  [ -n "$sha" ] && train_check "${MARKETING_OVERRIDE:-$(xcconfig_at "$sha" MARKETING_VERSION)}" || true
  line INFO "App Store Connect" "highest build: $(bn_asc_last 2>/dev/null || printf 'unreadable')"
}

cmd_check() {
  local ref=$1 name sha
  say "Preflight, profile $PROFILE (read-only). Config: $HMTF_CONFIG"
  local_checks "$ref"
  if is_manual; then
    sha=$(git -C "$REPO" rev-parse --verify --quiet "$ref^{commit}" 2>/dev/null || true)
    manual_checks "${sha:-$ref}" check
  elif have_key && [ "$P_KEY_TYPE" = team ] && command -v asc >/dev/null; then remote_checks "$ref"
  else
    for name in "app record" "key team" "identifiers (4)" "app group" "tester group" "version train" "highest build"; do
      line BLOCK "$name" "blocked: needs API key"
    done
  fi
  if [ "$CHECK_FAILS" -gt 0 ]; then say "$CHECK_FAILS item(s) missing or blocked. Steps: docs/testflight-direct.md"; exit 1; fi
  if [ "$CHECK_WARNS" -gt 0 ]; then say "All set, with $CHECK_WARNS warning(s) above to act on: hm-testflight ship --profile $PROFILE"
  else say "All set: hm-testflight ship --profile $PROFILE"; fi
}

# bundle_rid ID: the App Store Connect resource ID of a registered bundle ID, or nothing.
bundle_rid() {
  asc_env bundle-ids list --identifier "$1" --output json 2>/dev/null |
    jqr --arg id "$1" '[.. | objects | select(.type? == "bundleIds" and .attributes.identifier? == $id) | .id][0] // empty'
}

# bootstrap: registers what the key may register; prints the rest and who has to do it.
cmd_bootstrap() {
  local apply=1 suffix id cap gi rid have name
  if is_manual; then
    say "Profile $PROFILE signs manually: nothing to set up on App Store Connect. The certificate and profiles"
    say "come from Zayd: hm-testflight kit-add <kit folder>, then hm-testflight check."
    return 0
  fi
  if [ "$P_FOREIGN" = 1 ] && [ "$YES" != 1 ]; then
    apply=0; DRY_RUN=1
    say "Profile $PROFILE is Zayd's team: printing what would change. Run again with --yes once he agrees."
  fi
  if ! have_key; then
    line BLOCK "API key" "blocked: needs API key (see check)"
    say "Left for a person: the key itself. zayd: Zayd makes a team key with the Admin role. own: you do (docs/testflight-direct.md)."
    exit 1
  fi
  app_resolve || { say "No app record for $P_BUNDLE_ID. A person creates it on the web: Apps > + > New App (the public API cannot)."; exit 1; }
  say "App $P_APP_ID ($P_BUNDLE_ID). Identifiers and capabilities:"
  for suffix in "" .share .notification .widgets; do
    id=$P_BUNDLE_ID$suffix
    rid=$(bundle_rid "$id"); have=""
    if [ -z "$rid" ]; then
      name=$(printf '%s' "${suffix#.}" | awk '{print toupper(substr($0,1,1)) substr($0,2)}')
      run asc_env bundle-ids create --identifier "$id" --name "Prometheus${name:+ $name}" --platform IOS --output json ||
        warn "could not register $id"
      [ "$DRY_RUN" = 1 ] || rid=$(bundle_rid "$id")
    else
      have=$(asc_env bundle-ids capabilities list --bundle "$rid" --paginate --output json 2>/dev/null |
        jqr '[.. | objects | select(.type? == "bundleIdCapabilities" and has("attributes")) | .attributes.capabilityType] | join(",")')
    fi
    case "$suffix" in '') set -- PUSH_NOTIFICATIONS APP_GROUPS ;; .notification) set -- ;; *) set -- APP_GROUPS ;; esac
    for cap in "$@"; do
      if has_caps "$have" "$cap"; then say "  $id: $cap already on"; continue; fi
      run asc_env bundle-ids capabilities add --bundle "${rid:-<new id of $id>}" --capability "$cap" --if-exists skip \
        --output json || warn "could not add $cap to $id"
    done
  done
  gi=$(group_info "$P_GROUP" 2>/dev/null || true)
  if [ -z "$gi" ]; then
    run asc_env testflight groups create --app "$P_APP_ID" --name "$P_GROUP" --internal --access-all-builds --output json ||
      warn "could not create the group"
    [ "$DRY_RUN" = 1 ] || gi=$(group_info "$P_GROUP" 2>/dev/null || true)
  fi
  run asc_env testflight groups add-testers --group "${gi:+${gi%%$'\t'*}}${gi:-<new group id>}" --email "$P_TESTER_EMAIL" --output json ||
    warn "could not add $P_TESTER_EMAIL"
  say "Left for a person:"
  say "  - App Group group.$P_BUNDLE_ID: the first signed archive registers and assigns it (Admin key). By hand: Certificates, Identifiers & Profiles > Identifiers > App Groups."
  say "  - Time Sensitive Notifications on $P_BUNDLE_ID: Xcode enables it from the entitlements at the first signed archive."
  [ "$apply" = 1 ] || say "Nothing changed (no --yes)."
}
