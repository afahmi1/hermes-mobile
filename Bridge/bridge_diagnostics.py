"""Scroll diagnostics from the phone: how the chat list moved on real hardware, stored on this Mac only.

The app counts (App/Sources/ScrollDiagnostics.swift) and, while "Share scroll diagnostics with your Mac" is on,
posts one small report when it leaves the foreground (`POST /m/diagnostics/scroll`, feature `diagnostics_v1`).
Reports hold counts, a drift histogram, the app version, the iPhone model family and iOS's scroll-hitch ratio: no
chat text, chat ids or names, and nothing that names the phone. Each is stored with the time it arrived and its
own random id (so one sent twice counts once) in STATE_DIR/diagnostics/scroll.jsonl (mode 0600, trimmed to half
once it passes MAX_BYTES).

    python3 Bridge/bridge_diagnostics.py [--days N] [--json]

prints a summary per app build: what an improvement to scroll feel should move.
"""
import argparse
from collections import deque
import json
import os
from pathlib import Path
import re
import sys
import threading
import time

MOVES = ("land", "settle", "snap", "jump", "restore", "reveal", "rescue")
COUNTS = ("visits", "gestures", "fights", "jumps")
OPTIONAL_COUNTS = ("lost",)  # added after the first build that reports
MAX_BODY = 4096  # a report is a few hundred bytes
_ID = re.compile(r"[A-Za-z0-9-]{8,64}")
MAX_COUNT = 1_000_000
MAX_BYTES = 512 * 1024
_TEXT = re.compile(r"[A-Za-z0-9 ._,()-]{1,32}")
_lock = threading.Lock()
_recent_ids = deque(maxlen=200)
_recent_file = None


def _file_stamp(path):
    try:
        st = path.stat()
    except FileNotFoundError:
        return None
    return st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns


def _count(value):
    return isinstance(value, int) and not isinstance(value, bool) and 0 <= value <= MAX_COUNT


def clean(report):
    """The stored form of one report, or None when it isn't one. Unknown keys are dropped, never stored."""
    if not isinstance(report, dict) or report.get("v") != 1:
        return None
    out = {"v": 1}
    for key in ("version", "build", "os", "model"):
        value = report.get(key)
        if not isinstance(value, str) or not _TEXT.fullmatch(value):
            return None
        out[key] = value
    if report.get("id") is not None:
        if not isinstance(report["id"], str) or not _ID.fullmatch(report["id"]):
            return None
        out["id"] = report["id"]
    for key in COUNTS:
        if not _count(report.get(key)):
            return None
        out[key] = report[key]
    for key in OPTIONAL_COUNTS:
        if report.get(key) is not None:
            if not _count(report[key]):
                return None
            out[key] = report[key]
    moves = report.get("moves")
    if not isinstance(moves, dict) or set(moves) - set(MOVES) or not all(_count(v) for v in moves.values()):
        return None
    out["moves"] = {k: moves[k] for k in MOVES if moves.get(k)}
    restore = report.get("restore")
    if not isinstance(restore, list) or len(restore) != 4 or not all(_count(v) for v in restore):
        return None
    out["restore"] = restore
    ratio = report.get("hitch_ratio")
    if ratio is not None:
        if isinstance(ratio, bool) or not isinstance(ratio, (int, float)) or not 0 <= ratio <= 1000:
            return None
        out["hitch_ratio"] = round(float(ratio), 2)
    return out


def store(path, report, now=None):
    """Append a cleaned report. Returns False when it isn't valid. A report whose id is already stored (the phone
    sent it again because the first answer was lost) is accepted and not stored twice."""
    entry = clean(report)
    if entry is None:
        return False
    entry = {"at": round(time.time() if now is None else now, 3), **entry}
    path = Path(path)
    global _recent_file
    with _lock:
        stamp = (path, _file_stamp(path))
        if stamp != _recent_file:
            _recent_ids.clear()
            _recent_ids.extend(e.get("id") for e in read(path)[-200:])
            _recent_file = stamp
        if entry.get("id") and entry["id"] in _recent_ids:
            return True
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "a") as f:
            f.write(json.dumps(entry, separators=(",", ":")) + "\n")
        if path.stat().st_size > MAX_BYTES:
            lines = path.read_text().splitlines(keepends=True)
            tmp = path.with_name(path.name + ".tmp")
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                f.writelines(lines[len(lines) // 2:])
            os.replace(tmp, path)
            _recent_file = None  # reload retained rows after rotation
        else:
            _recent_ids.append(entry.get("id"))
            _recent_file = (path, _file_stamp(path))
    return True


def read(path, since=0.0):
    try:
        lines = Path(path).read_text().splitlines()
    except OSError:
        return []
    out = []
    for line in lines:
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if isinstance(entry, dict) and entry.get("at", 0) >= since:
            out.append(entry)
    return out


def summarize(entries):
    """Totals per app build, newest build first, with the rates worth watching."""
    builds = {}
    for e in entries:
        key = "%s (%s)" % (e.get("version", "?"), e.get("build", "?"))
        b = builds.setdefault(key, {"build": key, "reports": 0, "visits": 0, "gestures": 0, "fights": 0, "jumps": 0,
                                    "lost": 0,
                                    "moves": {}, "restore": [0, 0, 0, 0], "hitch_ratio": None, "last": 0,
                                    "models": set()})
        b["reports"] += 1
        for k in COUNTS + OPTIONAL_COUNTS:
            b[k] += e.get(k, 0)
        for k, v in e.get("moves", {}).items():
            b["moves"][k] = b["moves"].get(k, 0) + v
        b["restore"] = [x + y for x, y in zip(b["restore"], e.get("restore", [0, 0, 0, 0]))]
        if e.get("hitch_ratio") is not None and e["at"] >= b["last"]:
            b["hitch_ratio"] = e["hitch_ratio"]
        b["last"] = max(b["last"], e["at"])
        b["models"].add(e.get("model", "?"))
    rows = sorted(builds.values(), key=lambda b: b["last"], reverse=True)
    for b in rows:
        g = max(1, b["gestures"])
        b["models"] = sorted(b["models"])
        b["jumps_per_100_gestures"] = round(100 * b["jumps"] / g, 2)
        b["fights_per_100_gestures"] = round(100 * b["fights"] / g, 2)
        b["big_restores_per_100_gestures"] = round(100 * (b["restore"][2] + b["restore"][3]) / g, 2)
    return rows


def render(rows):
    if not rows:
        return "No scroll diagnostics yet. On the phone: Settings > Diagnostics > Share scroll diagnostics with your Mac."
    out = []
    for b in rows:
        moves = ", ".join("%s %d" % (k, b["moves"][k]) for k in MOVES if b["moves"].get(k)) or "none"
        hitch = "%.2f ms/s" % b["hitch_ratio"] if b["hitch_ratio"] is not None else "not reported yet"
        out.append("\n".join([
            "Prometheus %s, %d reports, last %s, %s" % (b["build"], b["reports"],
                                                       time.strftime("%Y-%m-%d %H:%M", time.localtime(b["last"])),
                                                       ", ".join(b["models"])),
            "  chats opened %d, scroll gestures %d" % (b["visits"], b["gestures"]),
            "  unexplained jumps %d (%.2f per 100 gestures)" % (b["jumps"], b["jumps_per_100_gestures"]),
            "  app scrolls during a gesture %d (should be 0)" % b["fights"],
            "  reader row put back: <2 pt %d, 2-20 %d, 20-100 %d, 100+ %d" % tuple(b["restore"]),
            "  reader's row replaced under them %d" % b["lost"],
            "  app scrolls: %s" % moves,
            "  iOS scroll hitches: %s" % hitch,
        ]))
    return "\n\n".join(out)


def default_path():
    from hm_project import _state_dir
    return _state_dir() / "diagnostics" / "scroll.jsonl"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--days", type=float, default=30)
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--path", default=None)
    args = parser.parse_args(argv)
    rows = summarize(read(args.path or default_path(), time.time() - args.days * 86400))
    print(json.dumps(rows, indent=2) if args.json else render(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())
