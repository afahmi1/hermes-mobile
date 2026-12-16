# shellcheck shell=bash
# key-add: put a downloaded App Store Connect key where the script reads it and record its IDs in config.
# The key is moved (a rename on the same volume), never copied, printed or passed as text.

# cfg_write NAME VALUE: sets NAME=VALUE in config.env (replacing the line, or appending), keeping mode 600.
cfg_write() {
  local name=$1 value=$2 tmp
  mkdir -p "$HMTF_CONFIG_DIR" && chmod 700 "$HMTF_CONFIG_DIR"
  tmp=$(mktemp "$HMTF_CONFIG_DIR/.config.XXXXXX") || return 1
  if [ -f "$HMTF_CONFIG" ]; then
    awk -v n="$name" -v v="$value" '
      $0 ~ "^[[:space:]]*" n "[[:space:]]*=" { if (!done) print n "=" v; done = 1; next }
      { print } END { if (!done) print n "=" v }' "$HMTF_CONFIG" > "$tmp"
  else
    printf '%s=%s\n' "$name" "$value" > "$tmp"
  fi
  chmod 600 "$tmp" && mv "$tmp" "$HMTF_CONFIG"
}

# cmd_key_add FILE: FILE is the AuthKey_<KEYID>.p8 Apple downloaded. ISSUER_ARG (--issuer) is optional.
cmd_key_add() {
  local src=${1:-} base id dest
  [ -n "$src" ] && [ -f "$src" ] || die "usage: hm-testflight key-add ~/Downloads/AuthKey_<KEYID>.p8 [--issuer <issuer-id>] [--profile zayd|own]"
  base=$(basename "$src")
  case "$base" in AuthKey_*.p8) id=${base#AuthKey_}; id=${id%.p8} ;; *) die "expected AuthKey_<KEYID>.p8, the name Apple gives the download" ;; esac
  case "$id" in ''|*[!A-Z0-9]*) die "no key ID in the file name $base" ;; esac
  [ "$(head -n 1 "$src" | tr -d '\r')" = "-----BEGIN PRIVATE KEY-----" ] || die "$src is not a .p8 private key"
  if [ -n "${ISSUER_ARG:-}" ] && ! [[ "$ISSUER_ARG" =~ ^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$ ]]; then
    die "--issuer takes the issuer ID shown above the team keys (a UUID)"
  fi
  mkdir -p "$HMTF_KEY_DIR" && chmod 700 "$(dirname "$HMTF_KEY_DIR")" "$HMTF_KEY_DIR"
  dest=$HMTF_KEY_DIR/$base
  if ! [ "$src" -ef "$dest" ]; then
    [ ! -e "$dest" ] || die "$dest already exists; remove the old key first if it was revoked"
    [ "$(stat -f %d "$src")" = "$(stat -f %d "$HMTF_KEY_DIR")" ] ||
      die "the key is on another volume; move it into $HMTF_KEY_DIR yourself (mv, not cp), then rerun"
    if ! mv -n "$src" "$dest" || [ -e "$src" ]; then die "could not move the key"; fi
  fi
  chmod 600 "$dest"
  cfg_write "${P_PREFIX}_KEY_ID" "$id"
  cfg_write "${P_PREFIX}_KEY_PATH" "$dest"
  if [ -n "${ISSUER_ARG:-}" ]; then cfg_write "${P_PREFIX}_ISSUER_ID" "$ISSUER_ARG"; fi
  say "Saved the key for profile $PROFILE at $dest (mode 600) and recorded it in $HMTF_CONFIG."
  [ -n "${ISSUER_ARG:-}" ] || say "Still needed: ${P_PREFIX}_ISSUER_ID in $HMTF_CONFIG (or rerun with --issuer)."
  say "Next: hm-testflight check --profile $PROFILE"
}
