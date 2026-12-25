#!/bin/bash
# The app's own wake detector on this Mac: its four source files, compiled into a small program and fed the W1 corpus in
# chunks, as a microphone would. Uses the audio and models the spike left behind and never rebuilds them.
#
#   bash Tests/WakeProbe/run-app.sh [W1 scratch] [results folder] [check ...]
#
# Checks (all of them when none is named, about an hour; one model process at a time):
#   build        compile only
#   missing      no models, or a download cut short: refused, nothing created
#   enrollment   4 voices, five takes each, then 64 clean clips
#   teaching     which takes teach a spelling: the phrases said, and other talk that got into a take
#   compare      live decision against the spike's stored one, with the reason for each difference
#   hits         all 1,600 `say` clips, live beside stored
#   readers      1,360 sentence openings by people in noise, the same way
#   same-breath  found end of the phrase against the true one
#   after-talk   talking, then the phrase, then waiting
#   failures     models that refuse to run: counted, and loaded anew by the next start
#   chunks       160, 1024 and 4800 samples at a time
#   tail-off, tail-on   an hour of people reading: false accepts and cost
#   enrolled-speech     all 2.35 hours, with every voice's enrolled spellings armed as well
#   download     only when named: fetches the models for real (104 MB), cuts it off, starts again
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
spike="${1:-$HOME/.hermes/cache/scratch/wake-probe}"
out="${2:-$HOME/.hermes/cache/scratch/standby-b2/probe}"
shift "$(( $# < 2 ? $# : 2 ))"
if (( $# == 0 )); then set -- missing failures enrollment teaching compare same-breath after-talk chunks tail-off tail-on enrolled-speech hits readers; fi
[[ -f "$spike/corpus/manifest.jsonl" && -d "$spike/models" ]] || { echo "Missing W1 corpus or models at $spike" >&2; exit 2; }
spike="$(cd "$spike" && pwd)"
mkdir -p "$out"/tmp
out="$(cd "$out" && pwd)"
export TMPDIR="$out/tmp"

# The sources are copied fresh every time, so the program cannot be built from an old copy of the app's files.
stage="$out/package"
sources="$stage/Sources/WakeAppProbe"
rm -rf "$sources"
mkdir -p "$sources"
cp "$here/AppProbe/Package.swift" "$here/Package.resolved" "$stage/"
cp "$here/AppProbe/"{AppProbe,StoredCheck,AfterTalk,DownloadCheck,TeachCheck,FailureCheck}.swift "$sources/"
for rel in WakePhrase.swift WakeGate.swift WakeDetecting.swift Device/FluidWakeDetector.swift; do
    original="$repo/App/Sources/Voice/$rel"
    cp "$original" "$sources/"
    cmp "$original" "$sources/${rel##*/}"
done
printf 'App files: %s\n' "$(cat "$sources"/{WakePhrase,WakeGate,WakeDetecting,FluidWakeDetector}.swift | shasum -a 256 | cut -c1-16)"
swift_args=(--package-path "$stage" --scratch-path "$out/build" -c release --force-resolved-versions)
if swift build "${swift_args[@]}" >"$out/compile.log" 2>&1; then
    printf 'App probe compile exit=0\n'
else
    rc=$?; printf 'App probe compile exit=%s (see %s)\n' "$rc" "$out/compile.log"; exit "$rc"
fi
probe="$(swift build "${swift_args[@]}" --show-bin-path)/WakeAppProbe"
[[ -x "$probe" ]]

ui_busy() {
    local pid name
    for pid in $(pgrep -f '[H]MUITests-Runner' || true) $(pgrep -f '[x]codebuild test' || true); do
        name=$(ps -p "$pid" -o comm= || true)
        case "${name##*/}" in HMUITests-Runner|xcodebuild) return 0;; esac
    done
    return 1
}

lock="$spike/.b2-model-run"
for check in "$@"; do
    case "$check" in
        build) continue;;
        missing|failures|download|enrollment|teaching|compare|hits|readers|same-breath|after-talk|chunks|tail-on|tail-off|enrolled-speech) ;;
        *) echo "Unknown app check: $check" >&2; exit 2;;
    esac
    # Don't trust a shell that merely contains the pgrep string; verify executable names.
    for ((attempt=0; attempt<40; attempt++)); do
        if ! ui_busy; then break; fi
        sleep 60
    done
    if (( attempt == 40 )); then echo "UI tests still active; did not run $check" >&2; exit 2; fi
    mkdir "$lock" || { echo "Another app probe owns the model run (or was killed: rmdir $lock)" >&2; exit 2; }
    trap 'rmdir "$lock"' EXIT
    {
        date '+%Y-%m-%d %H:%M:%S %Z'
        uptime
        ps -Ao %cpu,comm -r | /usr/bin/perl -ne 'print if $. <= 12'
    } >"$out/$check-load.txt"
    if /usr/bin/time -l "$probe" "$check" "$spike" "$out" "$out/$check.jsonl" >"$out/$check.log" 2>&1; then rc=0; else rc=$?; fi
    rmdir "$lock"
    trap - EXIT
    printf '%s exit=%s (log: %s)\n' "$check" "$rc" "$out/$check.log"
    if (( rc != 0 )); then exit "$rc"; fi
    rg -e '^model_load_s=' -e "^$check " -e 'maximum resident set size' -e 'peak memory footprint' "$out/$check.log"
done
