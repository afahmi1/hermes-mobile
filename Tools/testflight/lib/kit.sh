# shellcheck shell=bash
# kit-add: installs the App Store profiles from a signing kit (the folder Zayd sends) where Xcode reads them,
# records their names and the certificate in config, and prints the one command that imports the .p12.
# It never opens the .p12, never takes or stores a password, and writes nothing secret.

# cmd_kit_add DIR: DIR holds the .mobileprovision files (and usually the .p12).
cmd_kit_add() {
  local dir=${1:-} f tmp list name appid team uuid suffix id dest exp skip n=0 p12="" sha shas certs
  if [ -z "$dir" ] || [ ! -d "$dir" ]; then die "usage: hm-testflight kit-add <kit folder> [--profile zayd|own]"; fi
  dir=$(cd "$dir" && pwd)
  if ! tmp=$(hm_tmp) || ! list=$(hm_tmp) || ! certs=$(hm_tmp); then die "could not make a temp file"; fi
  mkdir -p "$HMTF_PP_DIR"
  say "Profiles in $dir for $P_BUNDLE_ID (team $P_TEAM_ID):"
  for f in "$dir"/*.mobileprovision; do
    [ -f "$f" ] || continue
    if ! pp_decode "$f" "$tmp"; then say "  skipped $(basename "$f"): not a provisioning profile"; continue; fi
    name=$(pb "$tmp" Name || true); uuid=$(pb "$tmp" UUID || true); team=$(pb "$tmp" TeamIdentifier:0 || true)
    appid=$(pb "$tmp" Entitlements:application-identifier || true); id=${appid#*.}; skip=""
    exp=$(plutil -extract ExpirationDate raw -o - "$tmp" 2>/dev/null || true)
    case "$id" in "$P_BUNDLE_ID") suffix="" ;; "$P_BUNDLE_ID".*) suffix=.${id#"$P_BUNDLE_ID".} ;; *) suffix=.none ;; esac
    case "$suffix" in ''|.share|.notification|.widgets) ;; *) skip="for $id, not one of the four bundles" ;; esac
    [ "$team" = "$P_TEAM_ID" ] || skip="team $team, not $P_TEAM_ID"
    if pb "$tmp" ProvisionedDevices >/dev/null; then skip="lists devices, so not an App Store profile"; fi
    [ "$(expiry_state "${exp:-x}")" != expired ] || skip="expired ${exp%%T*}"
    case "$uuid" in ''|*[!0-9A-Fa-f-]*) skip="no UUID" ;; esac
    if [ -n "$skip" ]; then say "  skipped $(basename "$f"): $skip"; continue; fi
    dest=$HMTF_PP_DIR/$uuid.mobileprovision
    if [ -f "$dest" ] && cmp -s "$f" "$dest"; then say "  '$name': installed already ($uuid)"
    else cp "$f" "$dest" && chmod 644 "$dest" && say "  '$name': installed as $dest"; fi
    printf '%s\t%s\t%s\n' "${suffix:-.app}" "$exp" "$name" >> "$list"
    pp_certs "$tmp" | cut -f1 | sort -u >> "$certs"
    n=$((n + 1))
  done
  rm -f "$tmp"
  [ "$n" -gt 0 ] || { rm -f "$list" "$certs"; die "no App Store profile for $P_BUNDLE_ID in $dir"; }
  # The newest profile per bundle is the one Xcode picks by name; record that name.
  for suffix in .app .share .notification .widgets; do
    name=$(awk -F'\t' -v s="$suffix" '$1 == s' "$list" | sort -t$'\t' -k2,2 | tail -n 1 | cut -f3)
    if [ -z "$name" ]; then say "  none for ${suffix#.}: ask Zayd for it"; continue; fi
    [ "$suffix" = .app ] && suffix=""
    cfg_write "${P_PREFIX}_$(pp_key "$suffix")" "$name"
  done
  # The certificate every installed profile lists.
  shas=$(sort "$certs" | uniq -c | awk -v n="$n" '$1 == n {print $2}')
  rm -f "$list" "$certs"
  if [ "$(printf '%s\n' "$shas" | grep -c .)" = 1 ]; then cfg_write "${P_PREFIX}_CERT_SHA1" "$shas"; sha=$shas
  else sha=""; say "The profiles do not share exactly one certificate: set ${P_PREFIX}_CERT_SHA1 by hand."; fi
  cfg_write "${P_PREFIX}_SIGNING" manual
  say "Recorded in $HMTF_CONFIG: ${P_PREFIX}_SIGNING=manual, the profile names${sha:+, ${P_PREFIX}_CERT_SHA1=$sha}."
  for f in "$dir"/*.p12; do if [ -f "$f" ]; then p12=$f; break; fi; done
  if [ -n "$sha" ] && security find-identity -v -p codesigning 2>/dev/null | grep -q -F "$sha"; then
    say "The certificate is in your keychain already. Next: hm-testflight check --profile $PROFILE"
    return 0
  fi
  say "Import the certificate yourself, once. A dialog asks for the .p12 password Zayd sent; type it there, not here:"
  say "  security import '${p12:-<the .p12 from the kit>}' -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign"
  say "Then: hm-testflight check --profile $PROFILE (if macOS asks to use the key, type your login password, Always Allow)"
}
