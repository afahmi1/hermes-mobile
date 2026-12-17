#!/bin/bash
# Ship Prometheus to TestFlight from this Mac: one command from a git ref to a build in TestFlight.
# Usage: Tools/testflight/ship.sh [--profile zayd|own] check|bootstrap|ship|status|key-add|kit-add [options] [ref]
# Docs: docs/testflight-direct.md. Config: ~/.config/hm-testflight/config.env (see config.env.example).
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=${HM_TESTFLIGHT_REPO:-$(git -C "$HERE" rev-parse --show-toplevel)}
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
# shellcheck source=lib/buildnum.sh
. "$HERE/lib/buildnum.sh"
# shellcheck source=lib/build.sh
. "$HERE/lib/build.sh"
# shellcheck source=lib/asc.sh
. "$HERE/lib/asc.sh"
# shellcheck source=lib/check.sh
. "$HERE/lib/check.sh"
# shellcheck source=lib/key.sh
. "$HERE/lib/key.sh"
# shellcheck source=lib/manual.sh
. "$HERE/lib/manual.sh"
# shellcheck source=lib/upload.sh
. "$HERE/lib/upload.sh"
# shellcheck source=lib/kit.sh
. "$HERE/lib/kit.sh"

usage() {
  cat <<'EOF'
hm-testflight: ship Prometheus to TestFlight from this Mac.

  check [ref]          read-only preflight: one line per requirement (exit 1 if anything is missing)
  bootstrap [--yes]    one-time App Store Connect setup the key allows; prints what is left for a person
  ship [ref]           fetch, archive ref (default origin/main), check, sign, check the IPA, upload, record
  status               last ship from this Mac; with an API key, the latest builds and their state
  key-add FILE         move a downloaded AuthKey_<KEYID>.p8 into ~/.appstoreconnect/private_keys (mode 600)
                       and record its IDs in config (add --issuer <issuer-id>)
  kit-add DIR          install the App Store profiles from a signing kit, record them in config, and print
                       the command that imports its .p12 (manual signing; no password is ever passed)

Signing (SIGNING in config): manual uses a distribution certificate in the login keychain and one App Store
profile per bundle, and uploads as the Apple ID in Xcode > Settings > Accounts. cloud (the default) signs and
uploads with a team API key.

Options:
  --profile zayd|own   which app (default: DEFAULT_PROFILE in config, else zayd)
  --ref REF            the git ref to check or ship (same as the positional ref)
  --dry-run            ship: print every command and stop before the archive; changes nothing
  --no-upload          ship: stop before the upload (manual: after the signed IPA check; cloud: after the
                       archive check)
  --unsigned           ship: unsigned archive (CODE_SIGNING_ALLOWED=NO), no key needed; implies --no-upload
  --work DIR           ship: use DIR for the source tree, derived data and logs (reused when it holds ref)
  --marketing-version X.Y.Z   ship: override MARKETING_VERSION (TestFlight-only builds after a version closes)
  --build N            ship: use build N; it must be above every number already used (after ITMS-90189)
  --yes                bootstrap and ship: allow identifier changes on the zayd profile (Zayd's team)
EOF
}

PROFILE_ARG="" CMD="" REF="" NO_UPLOAD=0 UNSIGNED=0 YES=0 WORK_OVERRIDE="" MARKETING_OVERRIDE="" ISSUER_ARG=""
BUILD_OVERRIDE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --profile) PROFILE_ARG=${2:?--profile needs zayd or own}; shift ;;
    --profile=*) PROFILE_ARG=${1#*=} ;;
    --ref) [ -z "$REF" ] || die "give the ref once"; REF=${2:?--ref needs a git ref}; shift ;;
    --dry-run) DRY_RUN=1 ;;
    --no-upload) NO_UPLOAD=1 ;;
    --unsigned) UNSIGNED=1; NO_UPLOAD=1 ;;
    --yes) YES=1 ;;
    --work) WORK_OVERRIDE=${2:?--work needs a folder}; shift ;;
    --marketing-version) MARKETING_OVERRIDE=${2:?--marketing-version needs X.Y.Z}; shift ;;
    --build) BUILD_OVERRIDE=${2:?--build needs a number}; shift ;;
    --issuer) ISSUER_ARG=${2:?--issuer needs the issuer ID}; shift ;;
    -h|--help|help) usage; exit 0 ;;
    -*) die "unknown option $1 (see --help)" ;;
    *) if [ -z "$CMD" ]; then CMD=$1; elif [ -z "$REF" ]; then REF=$1; else die "unexpected argument $1"; fi ;;
  esac
  shift
done
[ -n "$CMD" ] || { usage; exit 2; }
case "$MARKETING_OVERRIDE" in ''|[0-9]*.[0-9]*) ;; *) die "--marketing-version must look like 1.2.0" ;; esac
case "$BUILD_OVERRIDE" in ''|[1-9]|[1-9]*[0-9]) ;; *) die "--build takes a whole number above 0" ;; esac
case "$BUILD_OVERRIDE" in *[!0-9]*) die "--build takes a whole number above 0" ;; esac

cfg_load
profile_load "${PROFILE_ARG:-$(cfg DEFAULT_PROFILE zayd)}"

# choose_build SHA BASE: the build-number step. Sets BUILD. App Store Connect is asked only through a key.
choose_build() {
  local sha=$1 base=$2 repo_max state_last asc_last="" chosen
  repo_max=$(bn_repo_max "$sha"); state_last=$(state_get "$PROFILE" build)
  if [ "$UNSIGNED" != 1 ] && is_manual; then
    say "  App Store Connect not asked: manual signing has no API key. build-N tags, branch tips and the last ship count."
  elif [ "$UNSIGNED" = 1 ] || { [ "$DRY_RUN" = 1 ] && ! have_key; }; then
    show_cmd asc builds next-build-number --app "${P_APP_ID:-<app-id>}" --platform IOS --output json
    say "  App Store Connect not asked (no key or unsigned): the real run also counts its highest build."
  else
    asc_last=$(bn_asc_last) || die "could not read the highest build from App Store Connect"
  fi
  if [ "$P_NUMBERING" = shared ]; then
    bn_repo_sources "$sha" | sort -n | tail -n 4 | sed 's/^/  repo: /'
  fi
  chosen=$(bn_choose "$P_NUMBERING" "$base" "$repo_max" "$asc_last" "$state_last") || die "could not pick a build number"
  if [ -n "$BUILD_OVERRIDE" ]; then
    [ "$BUILD_OVERRIDE" -ge "$chosen" ] || die "--build $BUILD_OVERRIDE is used or below a used number: take $chosen or above"
    chosen=$BUILD_OVERRIDE
  fi
  BUILD=$chosen
  say "  App Store Connect last: ${asc_last:-none or not asked}; last ship here: ${state_last:-none} -> build $BUILD"
}

# cmd_ship REF: the whole run. Every step prints its command; --dry-run prints and runs nothing.
cmd_ship() {
  local ref=$1 sha subject base archive ipa_root summary_state manual=0
  if [ "$UNSIGNED" != 1 ] && is_manual; then manual=1; fi
  say "Ship $ref to TestFlight: profile $PROFILE, $P_BUNDLE_ID, team $P_TEAM_ID, $([ "$manual" = 1 ] && printf 'manual' || printf '%s' "$P_SIGNING") signing."
  [ "$DRY_RUN" = 1 ] && say "Dry run: commands are printed, nothing runs or changes."
  [ -n "$P_TEAM_ID" ] && [ -n "$P_BUNDLE_ID" ] || die "profile $PROFILE has no team or bundle ID; run check"
  if [ "$DRY_RUN" != 1 ]; then
    mac_locked && die "the Mac is locked: unlock it first (signing needs the login keychain)"
    if [ "$UNSIGNED" != 1 ] && [ "$manual" != 1 ]; then
      have_key || die "profile $PROFILE has no usable API key yet; run: hm-testflight check --profile $PROFILE"
      [ "$P_KEY_TYPE" = team ] || die "xcodebuild signs only with a team key (it needs an issuer ID); see the doc"
    fi
    mkdir -p "$HMTF_CONFIG_DIR" && chmod 700 "$HMTF_CONFIG_DIR"
    mkdir "$HMTF_CONFIG_DIR/ship.lock" 2>/dev/null || die "another ship is running (or crashed): $HMTF_CONFIG_DIR/ship.lock"
    trap 'rmdir "$HMTF_CONFIG_DIR/ship.lock" 2>/dev/null || true' EXIT
    caffeinate -dimsu -w $$ & # keep the Mac awake until this script exits
  fi

  say "1. Fetch"
  run git -C "$REPO" fetch --quiet --prune --tags origin || die "git fetch failed"
  sha=$(git -C "$REPO" rev-parse --verify --quiet "$ref^{commit}") || die "unknown ref $ref"
  SHA=$sha
  NOTES=$(notes_since "$sha" "$(state_get "$PROFILE" sha)")
  subject=$(git -C "$REPO" log -1 --format=%s "$sha")
  base=$(xcconfig_at "$sha" CURRENT_PROJECT_VERSION)
  VERSION=${MARKETING_OVERRIDE:-$(xcconfig_at "$sha" MARKETING_VERSION)}
  say "  $ref = ${sha:0:10} ($subject); Base.xcconfig: $VERSION ($base)"

  if [ "$manual" = 1 ]; then
    # The number comes first here: it needs no network, and the plan shows it even when a check stops the run.
    say "2. Build number ($P_NUMBERING numbering)"
    choose_build "$sha" "$base"
    say "3. Signing and store version (manual: certificate and profiles on this Mac, no API key)"
    manual_checks "$sha" ship
    [ "$CHECK_FAILS" -eq 0 ] || die "stopped before the archive: fix the MISS lines above (hm-testflight check lists them)"
  else
    say "2. App record and version train"
    if [ "$UNSIGNED" = 1 ]; then say "  skipped: unsigned build"
    elif [ "$DRY_RUN" = 1 ] && ! have_key; then
      show_cmd asc apps list --bundle-id "$P_BUNDLE_ID" --output json
      show_cmd asc versions list --app "${P_APP_ID:-<app-id>}" --platform IOS --paginate --output json
    else
      app_resolve || die "no App Store Connect app for $P_BUNDLE_ID (see check)"
      train_check "$VERSION" || exit 1
      # The first signed archive registers missing App IDs, capabilities and App Groups. On Zayd's team that
      # waits for --yes (his OK), like bootstrap does.
      if [ "$P_FOREIGN" = 1 ] && [ "$YES" != 1 ] && ! ids_report; then
        die "Xcode would register the missing identifiers above on Zayd's team. With his OK: bootstrap --yes, or ship --yes"
      fi
    fi
    say "3. Build number ($P_NUMBERING numbering)"
    choose_build "$sha" "$base"
  fi

  WORK_DIR=${WORK_OVERRIDE:-$HMTF_SCRATCH/$PROFILE-$BUILD-$(date +%Y%m%d-%H%M%S)}
  SRC_DIR=$WORK_DIR/src
  archive=$WORK_DIR/$PROFILE-$BUILD-$(date +%H%M%S).xcarchive
  say "4. Source tree: exactly ${sha:0:10}, in $SRC_DIR"
  show_cmd git -C "$REPO" archive --format=tar "$sha" "|" tar -x -C "$SRC_DIR"
  say "  App/Config/Signing.xcconfig for this build:"
  signing_xcconfig "$BUILD" | sed 's/^/    /'
  if [ "$DRY_RUN" != 1 ]; then
    src_export "$sha" "$SRC_DIR"
    signing_xcconfig "$BUILD" > "$SRC_DIR/App/Config/Signing.xcconfig"
  fi

  say "5. Archive (Release, any iPhone)"
  if [ "$DRY_RUN" = 1 ]; then
    archive_build "$archive" "$UNSIGNED"
    say "6. Check the archive: four bundle IDs, build $BUILD, version $VERSION, team, entitlements"
    if [ "$manual" = 1 ]; then
      say "7. Export a signed IPA (certificate ${P_CERT_SHA1:0:10} and the four App Store profiles)"
      ipa_export "$archive"
      say "8. Check the IPA: the same, plus aps-environment production, app group, App Store profile and expiry"
      [ "$NO_UPLOAD" = 1 ] && { say "Dry run: stops here with --no-upload. Nothing changed."; return 0; }
      manual_publish "$archive" "$ref"
      say "Dry run: stopped before the archive. Nothing changed."
      return 0
    fi
    [ "$NO_UPLOAD" = 1 ] && { say "Dry run: stops here with --no-upload. Nothing changed."; return 0; }
    say "7. Export for App Store Connect (cloud-managed distribution certificate)"
    ipa_export "$archive"
    say "8. Check the IPA: the same, plus aps-environment production, app group, App Store profile and expiry"
    publish_steps
    say "Dry run: stopped before the archive. Nothing changed."
    return 0
  fi
  [ ! -e "$archive" ] || die "$archive already exists"
  archive_build "$archive" "$UNSIGNED" || exit 1

  say "6. Check the archive"
  if [ "$UNSIGNED" = 1 ]; then verify_bundles "$archive/Products/Applications" unsigned || die "archive check failed"
  else verify_bundles "$archive/Products/Applications" archive || die "archive check failed"; fi
  if [ "$NO_UPLOAD" = 1 ] && [ "$manual" != 1 ]; then
    say "Stopped after the archive checks (--no-upload). Archive: $archive"
    return 0
  fi

  say "7. Export a signed IPA"
  ipa_export "$archive" || exit 1
  IPA=""
  for IPA in "$WORK_DIR"/export/*.ipa; do break; done
  [ -f "$IPA" ] || die "export made no .ipa"
  say "8. Check the IPA"
  mkdir -p "$WORK_DIR/ipa" && unzip -q -o "$IPA" -d "$WORK_DIR/ipa"
  ipa_root=$WORK_DIR/ipa/Payload
  verify_bundles "$ipa_root" ipa || die "IPA check failed; nothing was uploaded"

  if [ "$manual" = 1 ]; then
    if [ "$NO_UPLOAD" = 1 ]; then
      say "Stopped after the IPA check (--no-upload). Nothing was uploaded."
      say "Signed IPA: $IPA"
      say "Archive:    $archive"
    else
      manual_publish "$archive" "$ref" || exit 1
      manual_summary "$ref" "$sha" "$subject"
    fi
    if [ -z "$WORK_OVERRIDE" ]; then rm -rf "$WORK_DIR/DerivedData" "$WORK_DIR/src" "$WORK_DIR/ipa"; fi
    return 0
  fi

  publish_steps || exit 1
  state_record "$PROFILE" "$ref" "$sha" "$BUILD" "$VERSION" || warn "could not write $HMTF_STATE"
  summary_state=$(build_state_line)
  say ""
  say "Shipped:  Prometheus $VERSION ($BUILD) to TestFlight, profile $PROFILE ($P_BUNDLE_ID)"
  say "From:     $ref at ${sha:0:10}: $subject"
  say "State:    $summary_state"
  say "Testers:  group '${P_GROUP:-none}' (${P_TESTER_EMAIL:-no tester email set}); open TestFlight on the phone"
  say "Next:     $(next_step_line)"
  # The archive, IPA and logs stay for symbols and debugging; the big parts go unless --work named the folder.
  if [ -z "$WORK_OVERRIDE" ]; then rm -rf "$WORK_DIR/DerivedData" "$WORK_DIR/src" "$WORK_DIR/ipa"; fi
}

case "$CMD" in
  check) cmd_check "${REF:-origin/main}" ;;
  bootstrap) cmd_bootstrap ;;
  ship) cmd_ship "${REF:-origin/main}" ;;
  status) cmd_status ;;
  key-add) cmd_key_add "$REF" ;;
  kit-add) cmd_kit_add "$REF" ;;
  *) die "unknown command $CMD (check, bootstrap, ship, status, key-add, kit-add)" ;;
esac
