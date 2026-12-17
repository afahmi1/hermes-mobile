# shellcheck shell=bash
# Shared helpers for ship.sh: output, the command runner, config and profiles.
# Bash 3.2 (macOS /bin/bash): no associative arrays, guard empty arrays under set -u.

HMTF_CONFIG_DIR=${HM_TESTFLIGHT_CONFIG_DIR:-$HOME/.config/hm-testflight}
HMTF_CONFIG=$HMTF_CONFIG_DIR/config.env
HMTF_STATE=$HMTF_CONFIG_DIR/state.json
HMTF_KEY_DIR=$HOME/.appstoreconnect/private_keys
HMTF_SCRATCH=${HM_TESTFLIGHT_SCRATCH:-${TMPDIR:-/tmp}}
HMTF_SCRATCH=${HMTF_SCRATCH%/}/hm-testflight
# Zayd's team, as in Relay/wrangler.jsonc (APPLE_TEAM). Team and bundle IDs are public: every signed build carries them.
HMTF_ZAYD_TEAM=9H224CYHBX
HMTF_ZAYD_BUNDLE=wtf.zayd.hermesmobile
HMTF_PROFILE_KEYS="TEAM_ID BUNDLE_ID APP_ID KEY_ID ISSUER_ID KEY_PATH KEY_TYPE TESTER_EMAIL GROUP RELAY_HOST NUMBERING LOCALE
  SIGNING CERT_SHA1 PROFILE_APP PROFILE_SHARE PROFILE_NOTIFICATION PROFILE_WIDGETS"
# Manual signing: Xcode reads installed provisioning profiles here (the second folder is the pre-Xcode 16 one),
# and the Organizer lists archives kept under the archives folder.
HMTF_PP_DIR=${HM_TESTFLIGHT_PROFILES_DIR:-$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles}
HMTF_PP_DIRS=("$HMTF_PP_DIR")
if [ -z "${HM_TESTFLIGHT_PROFILES_DIR:-}" ]; then HMTF_PP_DIRS+=("$HOME/Library/MobileDevice/Provisioning Profiles"); fi
HMTF_ARCHIVES=${HM_TESTFLIGHT_ARCHIVES_DIR:-$HOME/Library/Developer/Xcode/Archives}
DRY_RUN=${DRY_RUN:-0}

say() { printf '%s\n' "$*"; }
warn() { printf 'hm-testflight: %s\n' "$*" >&2; }
die() { warn "$*"; exit 1; }

# One preflight line. Status: OK, MISS (something to fix), BLOCK (needs the API key first), WARN (works now,
# act soon), INFO.
CHECK_FAILS=0 CHECK_WARNS=0
line() {
  printf '%-5s %-24s %s\n' "$1" "$2" "$3"
  case "$1" in MISS|BLOCK) CHECK_FAILS=$((CHECK_FAILS + 1)) ;; WARN) CHECK_WARNS=$((CHECK_WARNS + 1)) ;; esac
}

# Prints a command shell-quoted, with the key ID, issuer ID and key path replaced by names.
# shellcheck disable=SC2016 # '"$NOTES"' is printed as the variable's name on purpose
show_cmd() {
  local out="" arg first=1
  for arg in "$@"; do
    if [ "$first" = 1 ] && [ "$arg" = asc_env ]; then arg=asc
    elif [ -n "${NOTES:-}" ] && [ "$arg" = "$NOTES" ]; then arg='"$NOTES"'
    elif [ -n "${P_KEY_ID:-}" ] && [ "$arg" = "$P_KEY_ID" ]; then arg='<key-id>'
    elif [ -n "${P_ISSUER_ID:-}" ] && [ "$arg" = "$P_ISSUER_ID" ]; then arg='<issuer-id>'
    elif [ -n "${P_KEY_PATH:-}" ] && [ "$arg" = "$P_KEY_PATH" ]; then arg='<key-path>'
    elif [ "$arg" = "|" ] || [[ "$arg" =~ ^\<[^\<\>]+\>$ ]]; then : # a pipe or a <placeholder>, printed as is
    else arg=$(printf '%q' "$arg")
    fi
    out="$out $arg"; first=0
  done
  printf '  $%s\n' "$out"
}

# run CMD...: prints the command; runs it unless this is a dry run.
run() {
  show_cmd "$@"
  [ "$DRY_RUN" = 1 ] && return 0
  "$@"
}

# Config: KEY=value lines, read literally (never sourced). Unknown keys are reported, not used.
cfg_allowed() {
  local key=$1 p k
  [ "$key" = DEFAULT_PROFILE ] && return 0
  for p in ZAYD OWN; do
    for k in $HMTF_PROFILE_KEYS; do [ "$key" = "${p}_$k" ] && return 0; done
  done
  return 1
}

cfg_load() {
  local file=${1:-$HMTF_CONFIG} raw key val
  [ -f "$file" ] || return 0
  while IFS= read -r raw || [ -n "$raw" ]; do
    raw=${raw#"${raw%%[![:space:]]*}"}
    case "$raw" in ''|'#'*) continue ;; esac
    case "$raw" in *=*) ;; *) warn "config: ignored a line without '='"; continue ;; esac
    key=${raw%%=*}; val=${raw#*=}
    key=${key%"${key##*[![:space:]]}"}
    val=${val#"${val%%[![:space:]]*}"}; val=${val%"${val##*[![:space:]]}"}
    case "$val" in \"*\") val=${val#\"}; val=${val%\"} ;; \'*\') val=${val#\'}; val=${val%\'} ;; esac
    # shellcheck disable=SC2088 # a literal ~/ in the file means the home folder
    case "$val" in '~/'*) val=$HOME/${val#\~/} ;; esac
    case "$key" in ''|*[!A-Z0-9_]*) warn "config: ignored setting '$key'"; continue ;; esac
    if cfg_allowed "$key"; then printf -v "CFG_$key" '%s' "$val"; else warn "config: unknown setting $key"; fi
  done < "$file"
}

# cfg NAME DEFAULT: the config value, or the default when unset or empty.
cfg() { local name="CFG_$1"; local v=${!name-}; printf '%s' "${v:-$2}"; }
# cfg_set NAME: true when the config file sets NAME (even to an empty value).
cfg_set() { local name="CFG_$1"; [ -n "${!name+x}" ]; }

# A setting from App/Config/Signing.xcconfig in the checkout (git-ignored, per person).
signing_value() {
  local file=$REPO/App/Config/Signing.xcconfig
  [ -f "$file" ] || return 0
  sed -n "s#^[[:space:]]*$1[[:space:]]*=[[:space:]]*\\([^[:space:]/]*\\).*#\\1#p" "$file" | tail -1
}

# profile_load zayd|own: sets P_* for the profile. Config wins over the built-in defaults.
profile_load() {
  local p d_team d_bundle d_numbering d_relay d_group
  case "$1" in
    zayd) p=ZAYD; d_team=$HMTF_ZAYD_TEAM; d_bundle=$HMTF_ZAYD_BUNDLE; d_numbering=shared; d_relay=keep; d_group= ;;
    own) p=OWN; d_team=$(signing_value DEVELOPMENT_TEAM); d_bundle=$(signing_value HERMES_BUNDLE_ID)
      d_numbering=independent; d_relay=; d_group=Internal ;;
    *) die "unknown profile '$1' (use zayd or own)" ;;
  esac
  PROFILE=$1
  P_PREFIX=$p
  P_TEAM_ID=$(cfg "${p}_TEAM_ID" "$d_team")
  P_BUNDLE_ID=$(cfg "${p}_BUNDLE_ID" "$d_bundle")
  P_APP_ID=$(cfg "${p}_APP_ID" "")
  P_KEY_ID=$(cfg "${p}_KEY_ID" "")
  P_ISSUER_ID=$(cfg "${p}_ISSUER_ID" "")
  P_KEY_TYPE=$(cfg "${p}_KEY_TYPE" team)
  P_KEY_PATH=$(cfg "${p}_KEY_PATH" "")
  if [ -z "$P_KEY_PATH" ] && [ -n "$P_KEY_ID" ]; then P_KEY_PATH=$HMTF_KEY_DIR/AuthKey_$P_KEY_ID.p8; fi
  P_TESTER_EMAIL=$(cfg "${p}_TESTER_EMAIL" "")
  P_GROUP=$(cfg "${p}_GROUP" "$d_group")
  P_NUMBERING=$(cfg "${p}_NUMBERING" "$d_numbering")
  P_LOCALE=$(cfg "${p}_LOCALE" en-US)
  # RELAY_HOST: "keep" uses the ref's Base.xcconfig value (push.zayd.wtf). Empty turns the relay off.
  if cfg_set "${p}_RELAY_HOST"; then P_RELAY_HOST=$(cfg "${p}_RELAY_HOST" ""); else P_RELAY_HOST=$d_relay; fi
  [ "$p" = ZAYD ] && P_FOREIGN=1 || P_FOREIGN=0
  # SIGNING: cloud (an API key signs with the team's cloud-managed certificate) or manual (a distribution
  # certificate in the login keychain plus one installed App Store profile per bundle; no API key).
  P_SIGNING=$(cfg "${p}_SIGNING" cloud)
  P_CERT_SHA1=$(cfg "${p}_CERT_SHA1" "" | tr '[:lower:]' '[:upper:]')
  case "$P_NUMBERING" in shared|independent) ;; *) die "${p}_NUMBERING must be shared or independent" ;; esac
  case "$P_KEY_TYPE" in team|individual) ;; *) die "${p}_KEY_TYPE must be team or individual" ;; esac
  case "$P_SIGNING" in cloud|manual) ;; *) die "${p}_SIGNING must be cloud or manual" ;; esac
}

is_manual() { [ "$P_SIGNING" = manual ]; }

# pp_key SUFFIX: the setting that names a bundle's profile ('' -> PROFILE_APP, .share -> PROFILE_SHARE).
pp_key() {
  case "$1" in '') printf PROFILE_APP ;; *) printf 'PROFILE_%s' "$(printf '%s' "${1#.}" | tr '[:lower:]' '[:upper:]')" ;; esac
}
# pp_name SUFFIX: the provisioning profile name configured for that bundle, or nothing.
pp_name() { cfg "${P_PREFIX}_$(pp_key "$1")" ""; }

# True when the profile has everything an App Store Connect call needs (the file itself is checked separately).
have_key() {
  [ -n "$P_KEY_ID" ] && [ -f "$P_KEY_PATH" ] || return 1
  [ "$P_KEY_TYPE" = individual ] || [ -n "$P_ISSUER_ID" ]
}

# asc with this profile's key from the environment: the key is passed as a path, never as content.
# DO_NOT_TRACK turns off asc's telemetry; ASC_BYPASS_KEYCHAIN keeps it away from the login keychain.
asc_env() {
  env DO_NOT_TRACK=1 ASC_BYPASS_KEYCHAIN=1 ASC_SPINNER_DISABLED=1 \
    ASC_KEY_ID="$P_KEY_ID" ASC_ISSUER_ID="$P_ISSUER_ID" ASC_PRIVATE_KEY_PATH="$P_KEY_PATH" \
    ASC_KEY_TYPE="$P_KEY_TYPE" asc "$@"
}

# Reads asc JSON from stdin and prints the jq result, or nothing when the input is not JSON.
jqr() { jq -r "$@" 2>/dev/null || true; }

file_mode() { stat -f '%Lp' "$1" 2>/dev/null; }
file_owner() { stat -f '%Su' "$1" 2>/dev/null; }

mac_locked() { ioreg -n Root -d1 -a 2>/dev/null | grep -A1 CGSSessionScreenIsLocked | grep -q '<true/>'; }
