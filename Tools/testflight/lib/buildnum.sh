# shellcheck shell=bash disable=SC2016
# (SC2016: the single-quoted $names below are jq variables, not shell ones.)
# Build numbers, the state file and What to Test notes.
# The number logic is plain functions over git and numbers, so Tests/test_testflight_ship.py can drive it.

# xcconfig_at REF NAME: a numeric setting (CURRENT_PROJECT_VERSION, MARKETING_VERSION) in Base.xcconfig at REF.
xcconfig_at() {
  git -C "$REPO" show "$1:App/Config/Base.xcconfig" 2>/dev/null |
    sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*\\([0-9][0-9.]*\\).*/\\1/p" | tail -1
}

# bn_max N...: the largest plain whole number among the arguments, or nothing.
bn_max() {
  local n best=""
  for n in "$@"; do
    case "$n" in ''|*[!0-9]*) continue ;; esac
    n=$((10#$n))
    if [ -z "$best" ] || [ "$n" -gt "$best" ]; then best=$n; fi
  done
  printf '%s' "$best"
}

# bn_repo_sources REF: "number place" lines for every number the repo has claimed: CURRENT_PROJECT_VERSION
# on origin/main, every origin/zayd/* tip and REF itself, and every build-N tag.
bn_repo_sources() {
  local r n
  for r in $(git -C "$REPO" for-each-ref --format='%(refname:short)' refs/remotes/origin/main 'refs/remotes/origin/zayd/*'); do
    n=$(xcconfig_at "$r" CURRENT_PROJECT_VERSION)
    if [ -n "$n" ]; then printf '%s %s\n' "$n" "$r"; fi
  done
  n=$(xcconfig_at "$1" CURRENT_PROJECT_VERSION)
  if [ -n "$n" ]; then printf '%s %s\n' "$n" "$1"; fi
  git -C "$REPO" tag -l 'build-*' | sed -n 's/^build-\([0-9][0-9]*\)$/\1 tag:build-\1/p'
}

# bn_repo_max REF: the highest number in bn_repo_sources.
bn_repo_max() {
  # shellcheck disable=SC2046
  bn_max $(bn_repo_sources "$1" | cut -d' ' -f1)
}

# bn_choose NUMBERING BASE REPO_MAX ASC_LAST STATE_LAST: prints the build number, or fails.
#   shared (zayd): one above every number anyone used: repo tips, build-N tags, App Store Connect, our last ship.
#   independent (own): BASE*1000+1 for the ref's build BASE (93 -> 93001), or one above the last upload when
#     that is higher. Unique, always rising, a plain integer (Changelog.currentBuild parses it with Int()).
bn_choose() {
  local numbering=$1 base=$2 repo_max=$3 asc_last=$4 state_last=$5 top cand
  case "$numbering" in
    shared)
      top=$(bn_max "$repo_max" "$asc_last" "$state_last")
      [ -n "$top" ] || return 1
      printf '%s' $((top + 1)) ;;
    independent)
      case "$base" in ''|*[!0-9]*) return 1 ;; esac
      cand=$((10#$base * 1000 + 1))
      top=$(bn_max "$asc_last" "$state_last")
      if [ -n "$top" ] && [ "$top" -ge "$cand" ]; then cand=$((top + 1)); fi
      printf '%s' "$cand" ;;
    *) return 1 ;;
  esac
}

# bn_asc_last: the highest build number App Store Connect holds for the app (all versions, in-flight uploads
# included). Prints nothing when the app has no builds; fails when the call fails.
bn_asc_last() {
  local json
  json=$(asc_env builds next-build-number --app "$P_APP_ID" --platform IOS --output json) || return 1
  printf '%s' "$json" | jq -e . >/dev/null 2>&1 || return 1
  printf '%s' "$json" | jqr '[.. | objects | select(has("latestObservedBuildNumber")) | .latestObservedBuildNumber][0] // empty'
}

# State: ~/.config/hm-testflight/state.json, {"zayd": {...last ship...}, "own": {...}, "history": [...]}.
state_get() {
  [ -f "$HMTF_STATE" ] || return 0
  jq -r --arg p "$1" --arg f "$2" '.[$p][$f] // empty' "$HMTF_STATE" 2>/dev/null || true
}

state_record() {
  local profile=$1 ref=$2 sha=$3 build=$4 version=$5 now tmp
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  mkdir -p "$HMTF_CONFIG_DIR" && chmod 700 "$HMTF_CONFIG_DIR"
  tmp=$(mktemp "$HMTF_CONFIG_DIR/.state.XXXXXX") || return 1
  { if [ -f "$HMTF_STATE" ]; then cat "$HMTF_STATE"; else printf '{}'; fi; } |
    jq --arg p "$profile" --arg ref "$ref" --arg sha "$sha" --argjson build "$build" --arg version "$version" \
      --arg at "$now" '{ref: $ref, sha: $sha, build: $build, version: $version, at: $at} as $s
        | .[$p] = $s | .history = ((.history // []) + [$s + {profile: $p}])' > "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp" && mv "$tmp" "$HMTF_STATE"
}

# notes_since SHA [LAST_SHA]: What to Test text: commit subjects after the last shipped commit (or the newest
# build-N tag before SHA), without merges, newest first, under App Store Connect's 4000-character limit.
notes_since() {
  local sha=$1 last=${2:-} from="" subjects count
  if [ -n "$last" ] && git -C "$REPO" merge-base --is-ancestor "$last" "$sha" 2>/dev/null && [ "$last" != "$sha" ]; then
    from=$last
  else
    from=$(git -C "$REPO" describe --tags --match 'build-*' --abbrev=0 "$sha^" 2>/dev/null || true)
  fi
  if [ -n "$from" ]; then
    subjects=$(git -C "$REPO" log --no-merges --format='- %s' "$from..$sha")
  else
    subjects=$(git -C "$REPO" log --no-merges --format='- %s' -n 20 "$sha")
  fi
  [ -n "$subjects" ] || subjects="- $(git -C "$REPO" log -1 --format=%s "$sha")"
  count=$(printf '%s\n' "$subjects" | wc -l | tr -d ' ')
  printf 'Built from %s.\n' "$(git -C "$REPO" rev-parse --short=10 "$sha")"
  printf '%s\n' "$subjects" | head -n 30 | cut -c1-200
  if [ "$count" -gt 30 ]; then printf -- '- and %s more commits\n' $((count - 30)); fi
}
