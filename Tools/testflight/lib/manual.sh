# shellcheck shell=bash disable=SC2016
# (SC2016: the single-quoted $names below are jq variables, not shell ones.)
# Manual signing preflight, read-only: the distribution identity, the four App Store profiles and their
# entitlements against the repo's, a key-use probe, the Xcode account that uploads, and the store version guard.
# The keychain is only read: security find-identity lists identities, and one throwaway codesign uses the key.

# The repo file that holds each bundle's entitlements (CODE_SIGN_ENTITLEMENTS in App/project.yml), by suffix.
HMTF_ENTITLEMENTS=":App/Resources/HermesMobile.entitlements .share:App/ShareExtension/ShareExtension.entitlements
  .notification:App/NotificationService/NotificationService.entitlements .widgets:App/Widgets/Widgets.entitlements"
HMTF_WARN_DAYS=45

hm_tmp() { mktemp "${TMPDIR:-/tmp}/hmtf.XXXXXX"; }

# pp_decode FILE OUT: the plist inside a provisioning profile's CMS envelope.
pp_decode() { security cms -D -i "$1" > "$2" 2>/dev/null; }

# pp_find NAME: the installed profile named NAME with the latest expiry, as "file<TAB>copies". Nothing if none.
pp_find() {
  local name=$1 dir f n exp best="" best_exp="" count=0 tmp pat
  pat=$(printf '%s' "$name" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')
  tmp=$(hm_tmp) || return 1
  for dir in "${HMTF_PP_DIRS[@]}"; do
    for f in "$dir"/*.mobileprovision; do
      [ -f "$f" ] || continue
      grep -a -q -F -- "$pat" "$f" || continue # the plist inside the envelope is plain text
      pp_decode "$f" "$tmp" || continue
      n=$(plutil -extract Name raw -o - "$tmp" 2>/dev/null) || continue
      [ "$n" = "$name" ] || continue
      exp=$(plutil -extract ExpirationDate raw -o - "$tmp" 2>/dev/null || true)
      count=$((count + 1))
      if [ -z "$best" ] || [[ "$exp" > "$best_exp" ]]; then best=$f; best_exp=$exp; fi
    done
  done
  rm -f "$tmp"
  if [ -n "$best" ]; then printf '%s\t%s\n' "$best" "$count"; fi
}

# pp_certs PLIST: "SHA1<TAB>base64 DER" for every certificate the decoded profile lists.
pp_certs() {
  local i=0 b64
  while b64=$(plutil -extract "DeveloperCertificates.$i" raw -o - "$1" 2>/dev/null); do
    printf '%s\t%s\n' "$(printf '%s' "$b64" | base64 -D | shasum -a 1 | awk '{print toupper($1)}')" "$b64"
    i=$((i + 1))
  done
}

# expiry_state ISO_DATE: ok, expired, unknown, or "soon DAYS" when fewer than HMTF_WARN_DAYS days are left.
expiry_state() {
  local e now
  e=$(date -j -u -f %Y-%m-%dT%H:%M:%SZ "$1" +%s 2>/dev/null) || { printf unknown; return 0; }
  now=$(date -u +%s)
  if [ "$e" -le "$now" ]; then printf expired
  elif [ $(((e - now) / 86400)) -lt "$HMTF_WARN_DAYS" ]; then printf 'soon %s' $(((e - now) / 86400))
  else printf ok; fi
}

# cert_expiry: the certificate's expiry (ISO date), from the copy a configured profile carries.
cert_expiry() {
  local suffix found tmp sha b64 end
  for suffix in "" .share .notification .widgets; do
    [ -n "$(pp_name "$suffix")" ] || continue
    found=$(pp_find "$(pp_name "$suffix")"); [ -n "$found" ] || continue
    tmp=$(hm_tmp) || return 1
    pp_decode "${found%%$'\t'*}" "$tmp" || { rm -f "$tmp"; continue; }
    while IFS=$'\t' read -r sha b64; do
      [ "$sha" = "$P_CERT_SHA1" ] || continue
      end=$(printf '%s' "$b64" | base64 -D | openssl x509 -inform der -noout -enddate 2>/dev/null | sed 's/^notAfter=//' || true)
      rm -f "$tmp"
      date -j -u -f '%b %d %T %Y %Z' "$end" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null
      return
    done <<EOF
$(pp_certs "$tmp")
EOF
    rm -f "$tmp"
  done
  return 1
}

identity_check() {
  local found exp state
  case "$P_CERT_SHA1" in
    '') line MISS certificate "set ${P_PREFIX}_CERT_SHA1 (kit-add records it; security find-identity -v -p codesigning lists it)"; return ;;
    *[!0-9A-F]*) line MISS certificate "${P_PREFIX}_CERT_SHA1 must be the certificate's SHA-1 (40 hex digits)"; return ;;
  esac
  found=$(security find-identity -v -p codesigning 2>/dev/null | grep -F "$P_CERT_SHA1" | sed -n 's/^[^"]*"\(.*\)".*/\1/p' | head -1 || true)
  if [ -z "$found" ]; then
    if security find-identity -p codesigning 2>/dev/null | grep -q -F "$P_CERT_SHA1"; then
      line MISS certificate "${P_CERT_SHA1:0:10} is in the keychain but not valid (expired or revoked): ask Zayd for a new certificate"
    else line MISS certificate "${P_CERT_SHA1:0:10} is not in the login keychain: import the .p12 (kit-add prints the command)"; fi
    return
  fi
  exp=$(cert_expiry || true); state=$(expiry_state "${exp:-x}")
  case "$state" in
    expired) line MISS certificate "$found expired ${exp%%T*}: ask Zayd for a new certificate and profiles" ;;
    soon*) line WARN certificate "$found expires ${exp%%T*} (in ${state#soon } days): ask Zayd to issue a new one and new profiles" ;;
    unknown) line OK certificate "$found, ${P_CERT_SHA1:0:10}, valid (expiry not readable from the profiles)" ;;
    *) line OK certificate "$found, ${P_CERT_SHA1:0:10}, valid until ${exp%%T*}" ;;
  esac
}

# targets_check SHA: the repo's .entitlements files are the four signed bundles'. A new target needs its own profile.
targets_check() {
  local f entry known extra=""
  while IFS= read -r f; do
    known=0
    for entry in $HMTF_ENTITLEMENTS; do [ "${entry#*:}" = "$f" ] && known=1; done
    [ "$known" = 1 ] || extra="$extra $f"
  done <<EOF
$(git -C "$REPO" ls-tree -r --name-only "$1" -- App 2>/dev/null | grep '\.entitlements$' || true)
EOF
  if [ -n "$extra" ]; then line MISS targets "unknown target entitlements:$extra. Ask Zayd for new profiles, then add the target to Tools/testflight"
  else line OK targets "app, share, notification, widgets: one profile each"; fi
}

# ent_want SUFFIX SHA: the entitlements the target asks for at SHA, as JSON, with the build variables a Release
# build on this profile fills in.
ent_want() {
  local entry path=""
  for entry in $HMTF_ENTITLEMENTS; do [ "${entry%%:*}" = "$1" ] && path=${entry#*:}; done
  [ -n "$path" ] || return 1
  git -C "$REPO" show "$2:$path" 2>/dev/null | sed -e "s/[$](AppIdentifierPrefix)/$P_TEAM_ID./g" \
    -e "s/[$](TeamIdentifierPrefix)/$P_TEAM_ID./g" -e "s/[$](PRODUCT_BUNDLE_IDENTIFIER)/$P_BUNDLE_ID$1/g" \
    -e "s/[$](HERMES_BUNDLE_ID)/$P_BUNDLE_ID/g" -e "s/[$](APS_ENVIRONMENT)/production/g" | plutil -convert json -o - -
}

# ent_missing WANT HAVE: each wanted entitlement the profile does not grant, one per line ("key" or "key (value)").
# A granted value ending in * covers every value with that prefix. "?" marks a value with an unknown $(VARIABLE).
ent_missing() {
  jq -rn --argjson want "$1" --argjson have "$2" '
    def grants($h; $v): if ($h | type) == "array" then any($h[]; grants(.; $v))
      elif ($h | type) == "string" and ($v | type) == "string" and ($h | endswith("*")) then $v | startswith($h | .[:-1])
      else $h == $v end;
    def one($k; $v): if ($v | type) == "string" and ($v | contains("$(")) then "?\($k) (\($v))"
      elif grants($have[$k]; $v) then empty else "\($k) (\($v))" end;
    $want | to_entries[] | .key as $k | .value as $v
    | if ($have | has($k) | not) then $k elif ($v | type) == "array" then ($v[] | one($k; .)) else one($k; $v) end'
}

ent_check() {
  local suffix=$1 sha=$2 prof=$3 part=$4 want have out bad unknown
  want=$(ent_want "$suffix" "$sha") || { line MISS "entitlements $part" "cannot read the target's .entitlements at ${sha:0:10}"; return; }
  have=$(plutil -extract Entitlements json -o - "$prof" 2>/dev/null) || have='{}'
  out=$(ent_missing "$want" "$have") || { line MISS "entitlements $part" "could not compare them (jq)"; return; }
  bad=$(printf '%s\n' "$out" | grep -v '^?' | grep . | paste -sd, - | sed 's/,/, /g' || true)
  unknown=$(printf '%s\n' "$out" | sed -n 's/^?//p' | paste -sd, - | sed 's/,/, /g' || true)
  if [ -n "$bad" ]; then line MISS "entitlements $part" "the profile does not grant $bad: ask Zayd for new profiles"
  elif [ -n "$unknown" ]; then line WARN "entitlements $part" "cannot resolve $unknown; compare it by hand"
  else line OK "entitlements $part" "grants every entitlement the target asks for ($(printf '%s' "$want" | jq length))"; fi
}

# pp_check SUFFIX SHA: one line for the bundle's profile and one for its entitlements.
pp_check() {
  local suffix=$1 sha=$2 part name found tmp id=$P_BUNDLE_ID$1 team appid exp state uuid copies bad=""
  part=${suffix#.}; part=${part:-app}; name=$(pp_name "$suffix")
  if [ -z "$name" ]; then
    line MISS "profile $part" "set ${P_PREFIX}_$(pp_key "$suffix") to the profile's name (kit-add records it)"; return
  fi
  found=$(pp_find "$name")
  if [ -z "$found" ]; then
    line MISS "profile $part" "'$name' is not installed: hm-testflight kit-add <kit folder>"; return
  fi
  copies=${found#*$'\t'}; tmp=$(hm_tmp) || return 1
  pp_decode "${found%%$'\t'*}" "$tmp" || { line MISS "profile $part" "'$name': cannot decode ${found%%$'\t'*}"; rm -f "$tmp"; return; }
  team=$(pb "$tmp" TeamIdentifier:0 || true); appid=$(pb "$tmp" Entitlements:application-identifier || true)
  exp=$(plutil -extract ExpirationDate raw -o - "$tmp" 2>/dev/null || true); uuid=$(pb "$tmp" UUID || true)
  [ "$team" = "$P_TEAM_ID" ] || bad="$bad; team $team, not $P_TEAM_ID"
  [ "$appid" = "$P_TEAM_ID.$id" ] || bad="$bad; made for $appid, not $P_TEAM_ID.$id"
  if pb "$tmp" ProvisionedDevices >/dev/null || [ "$(pb "$tmp" ProvisionsAllDevices)" = true ]; then
    bad="$bad; not an App Store profile (it lists devices)"
  fi
  [ "$(pb "$tmp" Entitlements:get-task-allow)" = false ] || bad="$bad; get-task-allow is not false (a development profile)"
  if [ -n "$P_CERT_SHA1" ] && ! pp_certs "$tmp" | cut -f1 | grep -q -x -F "$P_CERT_SHA1"; then
    bad="$bad; made for another certificate, not ${P_CERT_SHA1:0:10}"
  fi
  state=$(expiry_state "${exp:-x}")
  case "$state" in expired) bad="$bad; expired ${exp%%T*}" ;; unknown) bad="$bad; no readable expiry date" ;; esac
  if [ -n "$bad" ]; then line MISS "profile $part" "'$name':${bad#;}. Ask Zayd for new profiles"
  elif [ "${state%% *}" = soon ]; then
    line WARN "profile $part" "'$name' expires ${exp%%T*} (in ${state#soon } days): Zayd must issue new profiles before then"
  else
    line OK "profile $part" "'$name' (${uuid:0:8}), App Store, $id, until ${exp%%T*}$([ "$copies" -gt 1 ] && printf ', newest of %s' "$copies")"
  fi
  ent_check "$suffix" "$sha" "$tmp" "$part"
  rm -f "$tmp"
}

# key_probe: signs a throwaway copy of /usr/bin/true with the identity, for at most HM_TESTFLIGHT_PROBE_SECS (20).
# A keychain prompt makes codesign wait silently, so a timeout means the Mac is showing one.
key_probe() {
  local dir pid waited=0 rc=0 limit=${HM_TESTFLIGHT_PROBE_SECS:-20}
  [ -n "$P_CERT_SHA1" ] || { line INFO "private key" "not tried: no certificate set"; return; }
  if [ "$DRY_RUN" = 1 ]; then line INFO "private key" "not tried in a dry run (check tries it)"; return; fi
  if mac_locked; then line INFO "private key" "not tried: the Mac is locked"; return; fi
  dir=$(mktemp -d "${TMPDIR:-/tmp}/hmtf-probe.XXXXXX") || return 1
  cp /usr/bin/true "$dir/probe"
  codesign --force --sign "$P_CERT_SHA1" --timestamp=none "$dir/probe" > "$dir/log" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge "$limit" ]; then
      kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; rm -rf "$dir"
      line MISS "private key" "codesign waited ${limit}s: macOS is asking at the Mac to use the key. At the Mac, type the login password (the Mac's, not the .p12's), click Always Allow, then run check again"
      return
    fi
    sleep 1; waited=$((waited + 1))
  done
  wait "$pid" || rc=$?
  if [ "$rc" -eq 0 ]; then line OK "private key" "signs without a prompt (${waited}s)"
  elif grep -q errSecInternalComponent "$dir/log"; then line MISS "private key" "codesign cannot reach the key (errSecInternalComponent): unlock the Mac"
  else line MISS "private key" "codesign failed: $(tail -n 1 "$dir/log")"; fi
  rm -rf "$dir"
}

# xcode_accounts: how many Apple IDs are signed in to Xcode > Settings > Accounts. Never prints them.
xcode_accounts() {
  defaults export com.apple.dt.Xcode - 2>/dev/null | plutil -extract DVTDeveloperAccountManagerAppleIDLists json -o - - 2>/dev/null |
    jq -r '[.[]? | arrays | length] | add // 0' 2>/dev/null || true
}

account_check() {
  local n
  n=$(xcode_accounts); case "$n" in ''|*[!0-9]*) n=0 ;; esac
  if [ "$n" -gt 0 ]; then line OK "Xcode account" "$n Apple ID signed in (not shown): the upload uses it"
  else line MISS "Xcode account" "none: add your Apple ID (the one on Zayd's team) in Xcode > Settings > Accounts; the upload signs in with it"; fi
}

# store_lookup BUNDLE_ID: Apple's public lookup JSON. The version guard's one network call (tests fake curl).
store_lookup() { curl -fsS -m 15 "https://itunes.apple.com/lookup?bundleId=$1"; }

# store_live: the version on sale for P_BUNDLE_ID, nothing when none is, or a failure when the lookup fails.
store_live() {
  local json
  json=$(store_lookup "$P_BUNDLE_ID" 2>/dev/null) || return 1
  printf '%s' "$json" | jq -e '.resultCount | numbers' >/dev/null 2>&1 || return 1
  printf '%s' "$json" | jqr '.results[0].version // empty'
}

# ver_next VERSION: one patch step up (1.1.0 -> 1.1.1, 1.2 -> 1.2.1).
ver_next() { printf '%s' "$1" | awk -F. -v OFS=. '{ if (NF < 3) print $0 ".1"; else { $NF = $NF + 1; print } }'; }

# store_guard VERSION MODE: Apple refuses a build whose version is not above the one on sale. MODE ship: MISS and
# fail. MODE check: WARN (ship enforces it). A failed lookup warns and passes.
store_guard() {
  local v=$1 live fix
  if ! live=$(store_live); then line WARN "store version" "App Store lookup failed; going on. Apple refuses $v if it is not above the live version"; return 0; fi
  if [ -z "$live" ]; then line OK "store version" "nothing on sale for $P_BUNDLE_ID yet: $v is fine"; return 0; fi
  if ver_le "$v" "$live"; then
    fix="pass --marketing-version $(ver_next "$live"), or raise MARKETING_VERSION in Base.xcconfig (a PR)"
    if [ "$2" = ship ]; then line MISS "store version" "$live is live and Apple refuses $v: $fix"; return 1; fi
    line WARN "store version" "$live is live; ship stops on $v: $fix"; return 0
  fi
  line OK "store version" "$live is live; $v is higher"
}

# manual_checks SHA MODE: every manual-signing line, in order. MODE ship or check.
manual_checks() {
  local suffix
  identity_check
  targets_check "$1"
  for suffix in "" .share .notification .widgets; do pp_check "$suffix" "$1"; done
  key_probe
  account_check
  store_guard "${MARKETING_OVERRIDE:-$(xcconfig_at "$1" MARKETING_VERSION)}" "$2" || true
}
