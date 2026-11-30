#!/usr/bin/env python3
"""fileworks-hint: ways to open a file that work on this machine, offered as a fallback.

    fileworks-hint FILE [--max 4] [--json]

Finds the file's kind by extension (then by `file --mime-type` when the extension is unknown or missing), and prints
the recipes from recipes.json whose tools are installed here. Recipes whose tools are missing are listed after,
with the install line, so the agent (or a person) knows what would help. Standard library only.
"""
import json
import shlex
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
RECIPES = json.loads((HERE / "recipes.json").read_text())["kinds"]
MIME_KIND = {"video/": "video", "audio/": "audio", "image/": "image", "application/pdf": "pdf", "text/": "document",
             "application/zip": "archive", "application/x-7z": "archive", "application/x-rar": "archive",
             "application/gzip": "archive", "application/json": "data", "application/x-sqlite3": "data"}


def kinds_for(path):
    ext = path.suffix.lower().lstrip(".")
    found = [k for k, v in RECIPES.items() if ext and ext in v["ext"]]
    if not found and shutil.which("file"):
        try:
            mime = subprocess.run(["file", "-b", "--mime-type", str(path)], capture_output=True, text=True,
                                  timeout=5).stdout.strip()
        except Exception:
            mime = ""
        found = [k for prefix, k in MIME_KIND.items() if (mime or "").startswith(prefix)][:1]
    return found + ["any"]


def available(tool):
    if shutil.which(tool):
        return True
    return (Path.home() / ".local" / "bin" / tool).exists()


def hints(path, limit=4):
    path = Path(path)
    ready, missing, seen = [], [], set()
    kinds = kinds_for(path)
    ext = path.suffix.lower().lstrip(".")
    if not any(ext and ext in v["ext"] for k, v in RECIPES.items() if k != "any"):
        # The kind is only a guess from the bytes (no known extension): `file` can call any 2 KB of noise a Targa
        # image, so the "what is this file really" check comes first and is never the line the limit drops.
        kinds = ["any"] + [k for k in kinds if k != "any"]
    for kind in kinds:
        for r in RECIPES[kind]["recipes"]:
            ext = path.suffix.lower().lstrip(".")
            if "only" in r and ext not in r["only"]:
                continue
            if kind == "any" and len(kinds_for(path)) > 1 and not r["does"].startswith("what is this file"):
                continue
            if r["does"] in seen:
                continue
            seen.add(r["does"])
            run = r["run"].replace("{f}", shlex.quote(str(path))).replace("{out}", "$OUT")
            item = {"kind": kind, "does": r["does"], "run": run, "install": r["install"]}
            (ready if all(available(t) for t in r["needs"]) else missing).append(item)
    return ready[:limit], missing[:2]


def note(path, limit=4):
    """The text a bridge appends to its attachment note. Empty when nothing applies."""
    ready, missing = hints(path, limit)
    if not ready and not missing:
        return ""
    lines = ["If you don't already have a better way to open it, these work on this machine (OUT is any scratch folder):"]
    lines += ["- %s: `%s`" % (r["does"], r["run"]) for r in ready]
    if missing:
        lines.append("Not installed here, would help: " + "; ".join("%s (%s)" % (m["does"], m["install"]) for m in missing))
    return "\n".join(lines)


def main(argv):
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__.strip())
        return 0
    limit = int(argv[argv.index("--max") + 1]) if "--max" in argv else 4
    path = argv[0]
    if "--json" in argv:
        ready, missing = hints(path, limit)
        print(json.dumps({"ready": ready, "missing": missing}, indent=1))
    else:
        print(note(path, limit))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
