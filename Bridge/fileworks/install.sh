#!/bin/bash
# Installs the fileworks environment: a Python 3.12 venv with libraries for every common file type, plus
# `fileworks-python` and `markitdown` shims on PATH. Idempotent; rerun to update. macOS and Linux (WSL).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${FILEWORKS_HOME:-$HOME/.local/share/fileworks}"
BIN="$HOME/.local/bin"
command -v uv >/dev/null || { echo "uv is required (brew install uv)"; exit 1; }
mkdir -p "$ROOT" "$BIN"
[ -x "$ROOT/venv/bin/python" ] || uv venv --python 3.12 "$ROOT/venv"
# Install one at a time so a package without a wheel for this platform is reported, not fatal.
failed=()
while read -r pkg; do
  [[ -z "$pkg" || "$pkg" == \#* ]] && continue
  uv pip install --quiet --python "$ROOT/venv/bin/python" "$pkg" 2>/dev/null || failed+=("$pkg")
done < "$HERE/requirements.txt"
rm -f "$BIN/markitdown"
cat > "$BIN/fileworks-python" <<EOF
#!/bin/bash
# -E: ignore PYTHONPATH/PYTHONHOME from a host (Hermes, pyenv) so their packages never shadow ours.
exec "$ROOT/venv/bin/python" -E "\$@"
EOF
chmod +x "$BIN/fileworks-python"
printf '#!/bin/bash\nexec "%s/venv/bin/python" -E -m markitdown "$@"\n' "$ROOT" > "$BIN/markitdown"; chmod +x "$BIN/markitdown"
"$BIN/fileworks-python" "$HERE/selftest.py"
if [ ${#failed[@]} -gt 0 ]; then echo "not installed: ${failed[*]}"; fi
