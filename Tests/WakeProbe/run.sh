#!/bin/bash
# Builds the wake-phrase probe and runs the recommended detector, live, over the corpus: the headline tables.
# No phone and no simulator. Models, recordings, builds and results all go into the work dir, nothing into the repo.
#
#   Tests/WakeProbe/run.sh [work dir]          default work dir: $TMPDIR/wake-probe
#   WAKE_JOBS=4 Tests/WakeProbe/run.sh DIR     processes at a time (default 6)
#
# The first run downloads about 330 MB of models, 126 MB of LibriSpeech and streams the 2.4 GB Speech Commands archive
# to keep 190 MB of it. Later runs reuse whatever is already there; delete <work dir>/corpus to rebuild the clips.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="${1:-${TMPDIR:-/tmp}/wake-probe}"
jobs="${WAKE_JOBS:-6}"
mkdir -p "$work"/{tmp,models,downloads,results}
work="$(cd "$work" && pwd)"
export TMPDIR="$work/tmp" PYTHONDONTWRITEBYTECODE=1
python=python3
if ! python3 -c 'import numpy' 2>/dev/null; then
  [ -x "$work/venv-numpy/bin/python" ] || { python3 -m venv "$work/venv-numpy" && "$work/venv-numpy/bin/pip" -q install numpy; }
  python="$work/venv-numpy/bin/python"
fi

cd "$work/downloads"
if [ ! -d LibriSpeech/dev-clean-2 ]; then
  curl -fSL -C - --retry 5 -o dev-clean-2.tar.gz https://www.openslr.org/resources/31/dev-clean-2.tar.gz
  tar xzf dev-clean-2.tar.gz
fi
if [ ! -d speech_commands/sheila ]; then
  mkdir -p speech_commands
  curl -fsSL --retry 3 https://storage.googleapis.com/download.tensorflow.org/data/speech_commands_v0.02.tar.gz |
    tar xzf - -C speech_commands ./happy ./marvin ./sheila ./LICENSE ./README.md
fi
cd "$work"

swift build -c release --package-path "$here" --scratch-path "$work/build" >&2
probe="$(swift build -c release --package-path "$here" --scratch-path "$work/build" --show-bin-path)/WakeProbe"
[ -f corpus/manifest.jsonl ] || "$python" "$here/Corpus/make.py" "$work" "$probe" >&2

settings=(--models "$work/models" --corpus "$work/corpus" --enroll own --rest 200 --cooldown 8)
# One clip first, alone, so the models are downloaded once and not by every process at the same time.
"$probe" detect "${settings[@]}" --kinds positive --match hey-hermes.Samantha.0.command.clean --out "$work/tmp/first.jsonl"
rm -rf results/detect
seq 0 $((jobs - 1)) | xargs -P "$jobs" -I{} "$probe" detect "${settings[@]}" \
  --kinds positive,real,name,near,speech,music,noise,silence --shard "{}/$jobs" --out "$work/results/detect/part-{}.jsonl"
"$python" "$here/Corpus/headline.py" "$work"
