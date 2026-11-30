#!/bin/bash
# Build the icon set and copy it into the asset catalog as template vectors.
# Usage: App/Icons/sync.sh   (from anywhere; PYTHON may point at a Python with picosvg installed)
# Steps: draw-icons `build` (lints, writes App/Icons/*.svg), then flatten.py per source into
# App/Resources/Assets.xcassets/Icons/<name>.imageset with Preserve Vector Data and template rendering.
set -euo pipefail
cd "$(dirname "$0")/../.."
python="${PYTHON:-python3}"
if ! "$python" -c 'import picosvg' 2>/dev/null; then
  echo "sync.sh needs picosvg: $python -m pip install picosvg (or set PYTHON to a venv that has it)" >&2
  exit 1
fi
skill="${DRAW_ICONS:-$HOME/.claude/skills/draw-icons}"
node "$skill/scripts/icons.js" build
stroke=$(awk '/^  stroke:/ {print $2; exit}' icons.yaml)
catalog=App/Resources/Assets.xcassets/Icons
rm -rf "$catalog"
mkdir -p "$catalog"
printf '{\n  "info" : { "author" : "xcode", "version" : 1 },\n  "properties" : { "provides-namespace" : true }\n}\n' > "$catalog/Contents.json"
for src in App/Icons/source/*.svg; do
  name=$(basename "$src" .svg)
  set="$catalog/$name.imageset"
  mkdir -p "$set"
  "$python" App/Icons/flatten.py "$src" "$stroke" "$set/$name.svg"
  printf '{\n  "images" : [ { "filename" : "%s.svg", "idiom" : "universal" } ],\n  "info" : { "author" : "xcode", "version" : 1 },\n  "properties" : {\n    "preserves-vector-representation" : true,\n    "template-rendering-intent" : "template"\n  }\n}\n' "$name" > "$set/Contents.json"
done
echo "Synced $(ls App/Icons/source/*.svg | wc -l | tr -d ' ') icons into $catalog"
