#!/bin/bash
# Runs the phone's recognizer model on the Mac (FluidAudio 0.17.7, Parakeet Realtime EOU 120M, 160 ms chunks, CPU)
# against speech made with `say`, and prints when its end-of-utterance callback fires, in audio time.
# No phone and no simulator. It shows what the model and FluidAudio do, not how they do on a real voice in a room.
#
#   Tests/VoiceEouProbe/run.sh [work dir] [debounce ms ...]
#
# Default work dir: $TMPDIR/voice-eou-probe. Default debounce: 0, the app's setting
# (FluidVoiceRecognizer.endOfUtteranceDebounceMs). The first run downloads the model, about 220 MB, into the work
# dir and builds FluidAudio there; nothing is written into the repo.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="${1:-${TMPDIR:-/tmp}/voice-eou-probe}"
[ $# -gt 0 ] && shift
mkdir -p "$work/clips" "$work/models"
clip() { [ -f "$work/clips/$1.aiff" ] || say -o "$work/clips/$1.aiff" "$2"; }
clip question "what time is it in Tokyo"
clip command "check the logs"
clip statement "I need to restart the gateway"
clip part1 "check the logs"
clip part2 "for today"
clip trailing "check the logs and"
swift build --package-path "$here" --scratch-path "$work/build" >&2
bin="$(swift build --package-path "$here" --scratch-path "$work/build" --show-bin-path)"
[ $# -gt 0 ] || set -- 0
for debounce in "$@"; do
  "$bin/EouProbe" "$work/models" "$work/clips" "$debounce"
done
