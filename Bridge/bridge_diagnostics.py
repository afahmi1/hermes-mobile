"""Scroll diagnostics from the phone: how the chat list moved on real hardware, stored on this Mac only.

The app counts (App/Sources/ScrollDiagnostics.swift) and, while "Share scroll diagnostics with your Mac" is on,
posts one small report when it leaves the foreground (`POST /m/diagnostics/scroll`, feature `diagnostics_v1`).
Reports hold counts, a drift histogram, the app version, the iPhone model family and iOS's scroll-hitch ratio: no
chat text, chat ids or names, and nothing that names the phone. Each is stored with the time it arrived and its
own random id (so one sent twice counts once) in STATE_DIR/diagnostics/scroll.jsonl (mode 0600, trimmed to half
once it passes MAX_BYTES).

    python3 Bridge/bridge_diagnostics.py [--days N] [--json]

prints a summary per app build: what an improvement to scroll feel should move.

Use --kind voice to read one content-free snapshot per voice session (voice.jsonl).

Use --kind voice-latency to read the bridge's own per-turn timings (voice-latency.jsonl): the last 20 voice turns as
a table (ms since the phone's send arrived), then the median and worst of the main gaps and the replies without sound.

Use --kind standby for one summary of what the wake-phrase standby did on the phone (standby.jsonl): hours armed, wakes,
pauses and resumes, battery, memory, and the ear test's answers. --days counts back from now by the phone's own times.
Then each interruption by itself: what iOS said, which call of which try failed and how, and whether it came back.
"""
import argparse
from collections import Counter, deque
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import statistics
import sys
import threading
import time

from bridge_latency import SPEECH_ERRORS
from bridge_standby import WORDS as _TUNING

try:
    import fcntl
except ImportError:  # not on Windows
    fcntl = None

MOVES = ("land", "settle", "snap", "jump", "restore", "reveal", "rescue")
COUNTS = ("visits", "gestures", "fights", "jumps")
OPTIONAL_COUNTS = ("lost",)  # added after the first build that reports
MAX_BODY = 4096  # a report is a few hundred bytes
_ID = re.compile(r"[A-Za-z0-9-]{8,64}")
MAX_COUNT = 1_000_000
MAX_BYTES = 512 * 1024
STANDBY_MAX_BYTES = 4 * 1024 * 1024  # kind `standby`: about 11000 beats, a week at one a minute
LATENCY_MAX_BYTES = 256 * 1024  # about 400 rows; older half is dropped past this
LATENCY_SHOWN = 20
PATHS = {f"/m/diagnostics/{kind}": kind for kind in ("scroll", "voice", "standby")}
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


_VOICE_COUNTS = ("stream_bytes", "pcm_received_ms", "scheduled_ms", "played_ms", "gate_barges",
                 "engine_starts", "configuration_changes", "interruptions",
                 "enqueue_dropped_not_running", "route_changes")
# Older phones still post duck counters; newer phones send recovery and stream starvation metrics instead.
# From build 99 the phone also counts what the recognizer's end-of-utterance did to hands-free turns:
# eou_signals (heard in a turn), eou_sends (turns it ended before the silence hold), eou_cancelled (he spoke
# again while one was waiting) and eou_resumed (he spoke within 2 s of a turn it ended: a likely cut-off).
# From build 100 it counts drafts (contract v1.4): drafts_sent (POSTs), drafts_cancelled (DELETEs) and
# drafts_attached (sends that named a draft).
_VOICE_OPTIONAL_COUNTS = ("gate_mutes", "gate_unmutes", "gate_muted_ms", "underruns", "rescheduled_ms", "restarts_mid_reply",
                          "eou_signals", "eou_sends", "eou_cancelled", "eou_resumed",
                          "drafts_sent", "drafts_cancelled", "drafts_attached")
_VOICE_FLAGS = ("echo_cancellation", "headset_microphone_used")
_VOICE_FRAMES = set("pcm sentence_start turn_end flushed keepalive end unknown_event unknown_wire".split())
_VOICE_ERRORS = set(("audio_start audio_restart recognizer stream_closed stream_http stream_io frame_parse "
                     "audio_buffer barge attach send steer speech_ended").split())
_VOICE_PORTS = set(("speaker receiver microphone headphones headset_mic bluetooth_hfp bluetooth_a2dp bluetooth_le "
                    "usb airplay car hdmi line_in line_out other").split())


def _voice_count(value):
    return type(value) is int and 0 <= value < (1 << 53)


def clean_voice(report):
    if not isinstance(report, dict) or type(report.get("v")) is not int or report["v"] != 1:
        return None
    if not isinstance(report.get("id"), str) or not re.fullmatch(r"[A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}", report["id"]):
        return None
    if not _count(report.get("revision")) or not report["revision"] or type(report.get("ended")) is not bool:
        return None
    for key in ("version", "build"):
        if not isinstance(report.get(key), str) or not re.fullmatch(r"(?:[0-9.]{1,24}|unknown)", report[key]):
            return None
    if not all(_voice_count(report.get(key)) for key in _VOICE_COUNTS):
        return None
    out = {key: report[key] for key in ("v", "id", "revision", "ended", "version", "build") + _VOICE_COUNTS}
    for key in _VOICE_OPTIONAL_COUNTS:
        if key in report:
            if not _voice_count(report[key]):
                return None
            out[key] = report[key]
    for key in _VOICE_FLAGS:
        if key in report:
            if type(report[key]) is not bool:
                return None
            out[key] = report[key]
    if "bluetooth_output" in report:
        if report["bluetooth_output"] not in ("a2dp", "hfp", "none"):
            return None
        out["bluetooth_output"] = report["bluetooth_output"]
    for key, allowed in (("frames", _VOICE_FRAMES), ("errors", _VOICE_ERRORS)):
        values = report.get(key)
        if not isinstance(values, dict) or set(values) - allowed or not all(_voice_count(n) for n in values.values()):
            return None
        out[key] = values
    volume = report.get("output_volume_pct")
    if volume is not None:
        if not _count(volume) or volume > 100:
            return None
        out["output_volume_pct"] = volume
    routes = report.get("routes")
    if not isinstance(routes, list) or len(routes) > 12:
        return None
    out["routes"] = []
    for route in routes:
        if not isinstance(route, dict) or route.get("at") not in ("start", "change"):
            return None
        for key in ("input", "output"):
            ports = route.get(key)
            if not isinstance(ports, list) or len(ports) > 8 or not all(isinstance(p, str) and p in _VOICE_PORTS for p in ports):
                return None
        if not _count(route.get("volume_pct")) or route["volume_pct"] > 100:
            return None
        out["routes"].append({key: route[key] for key in ("at", "input", "output", "volume_pct")})
    return out


# Kind `standby`: what the wake-phrase standby did on the phone, one row per event. docs/voice/STANDBY.md, section 10,
# owns these lists. A field's rule is bool, a range (a whole number), a (low, high) pair (a measurement, whole or not),
# a frozenset (one of these words), a list around one (some of these words) or a pattern. Nothing else is taken, so
# what he said, the phrase and a device's name have no way in.
def _words(text):
    return frozenset(text.split())


STANDBY_ROWS = 24
_DAY = 86400
_COUNT = range(10 ** 10 + 1)  # tap buffers are counted for the whole arming and pass MAX_COUNT in little over a day
_CODE = range(-2 ** 63, 2 ** 63)  # whatever an NSError holds: refusing an odd one would lose the post that reports it
_MS, _PERCENT = (0, 60_000), (0, 100)
_RECIPE, _FOURCC = re.compile(r"[a-z0-9_]{1,24}"), re.compile(r"[ -~]{4}")
_RELEASE = re.compile(r"[0-9.]{1,24}|unknown")
_PORTS = _words("speaker receiver headphones bt_a2dp bt_hfp bt_le airplay carplay usb hdmi line mic_builtin "
                "mic_headset mic_bt other")
STANDBY_HEAD = {"v": range(1, 3), "arm": re.compile(r"[A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}"),
                "version": _RELEASE, "build": _RELEASE}
STANDBY_EVENTS = {
    "arm": {"recipe": _RECIPE, "out": _PORTS, "in": _PORTS, "rate": (0, 384_000),
            "why": _words("user foreground intent")},
    "disarm": {"why": _words("user signed_out gateway not_ready failed")},
    "pause": {"why": _words("interrupted call needs_foreground borrower")},
    "resume": {"step": range(6), "ok": bool, "code": _CODE},
    "wake": {"score": (-100, 0), "look": _COUNT, "look_ms": _MS, "variant": _COUNT, "sent": bool},
    "conv": {"why": _words("silence goodbye no_speech error user interrupted"), "turns": _COUNT, "secs": (0, _DAY)},
    "stall": {"n": _COUNT},
    "restart": {"n": _COUNT},
    "error": {"code": _CODE, "fourcc": _FOURCC, "at": _words("arm engine resume detector conversation play")},
    "beat": {"up": (0, 366 * _DAY), "batt": _PERCENT, "chg": bool, "therm": _words("nominal fair serious critical"),
             "lpm": bool, "gate_pct": _PERCENT, "looks": _COUNT, "look_ms_p50": _MS, "look_ms_p90": _MS,
             "stage2_pct": _PERCENT, "bufs": _COUNT, "zero_bufs": _COUNT, "out": _PORTS, "other": bool,
             "mem_mb": (0, 65_536), "wakes": _COUNT,
             "state": _words("off arming listening conversation paused failed")},
    "ear": {"recipe": _RECIPE, "ans": _words("same click different"),
            "diffs": [_words("quieter thinner earpiece bt_quality paused")], "sham": bool, "part": range(1, 3),
            "out": _PORTS},
}
# What a report of version 2 may hold on top (feature `standby_diagnostics_v2`; docs/voice/bridge.md, "Version 2"). `intr`:
# what iOS said about an interruption, one row for its old notification and the one of iOS 27 together. `try`: one call of
# one try to get the microphone back. `n` numbers the interruptions of an arming, and `since` counts seconds from its
# beginning. A report of version 1 with any of it is refused, as it always was.
_REASONS = _words("default app_was_suspended built_in_mic_muted scene_was_backgrounded route_disconnected "
                  "device_unauthenticated other")
_AROUND = {"app": _words("active inactive background"), "other": bool, "since": range(_DAY + 1), "left": range(1000)}
STANDBY_ADDED = {
    "intr": {"n": _COUNT, "old": _words("began ended"), "new": _words("inactive recommendation"), "reason": _REASONS,
             "resume": bool, "suspended": bool, "src": _words("app system other"), "why": _REASONS,
             "rec": _words("should_resume should_not_resume other"), **_AROUND},
    "try": {"n": _COUNT, "step": range(6), "call": _words("activate start deactivate"), "ok": bool, "code": _CODE,
            "domain": _words("avfaudio osstatus other"), "ms": _MS, "order": frozenset(_TUNING["resume_order"]),
            "starts": range(1, 7), "deact": frozenset(_TUNING["resume_deactivate"]), **_AROUND},
    "pause": {"n": _COUNT}, "resume": {"n": _COUNT},
    "conv": {"why": STANDBY_EVENTS["conv"]["why"] | {"no_audio"}},
}
_STANDBY_RULES = {1: STANDBY_EVENTS, 2: {event: {**STANDBY_EVENTS.get(event, {}), **STANDBY_ADDED.get(event, {})}
                                         for event in (*STANDBY_EVENTS, "intr", "try")}}


def _fits(value, rule):
    if rule is bool:
        return type(value) is bool
    if isinstance(rule, range):
        return type(value) is int and value in rule
    if isinstance(rule, tuple):
        return type(value) in (int, float) and rule[0] <= value <= rule[1]  # NaN is never between them
    if isinstance(rule, list):
        return type(value) is list and len(value) <= len(rule[0]) and all(_fits(word, rule[0]) for word in value)
    return isinstance(value, str) and (value in rule if isinstance(rule, frozenset) else bool(rule.fullmatch(value)))


def _standby_row(row, times, events):
    """True when a row is one of the contract's events and every field is that event's own and inside its rule."""
    if not isinstance(row, dict) or not isinstance(row.get("e"), str) or row["e"] not in events:
        return False
    rules = {"t": times, **events[row["e"]]}
    return "t" in row and all(key == "e" or key in rules and _fits(row[key], rules[key]) for key in row)


def clean_standby(report, now):
    """The lines to store, one per row, or None: anything outside the lists refuses the whole report."""
    if (not isinstance(report, dict) or set(report) != {*STANDBY_HEAD, "rows"}
            or not all(_fits(report[key], rule) for key, rule in STANDBY_HEAD.items())):
        return None
    rows, times = report["rows"], range(int(now) - _DAY, int(now) + _DAY + 1)
    events = _STANDBY_RULES[report["v"]]
    if (type(rows) is not list or not 0 < len(rows) <= STANDBY_ROWS
            or not all(_standby_row(row, times, events) for row in rows)):
        return None
    # The other kinds call this time `at`. Here an error row has an `at` of its own: where it happened.
    head = {"received": round(now, 3), "arm": report["arm"], "version": report["version"], "build": report["build"]}
    return [{**head, **row} for row in rows]


def _store_voice(path, entry):
    """Replace a background checkpoint with the newer snapshot, including on out-of-order delivery."""
    with _lock:
        rows = read(path)
        for i, row in enumerate(rows):
            if row.get("id") == entry["id"]:
                if row.get("revision", 0) >= entry["revision"] or (row.get("ended") and not entry["ended"]):
                    return True
                rows.pop(i)
                break
        rows.append(entry)
        lines = [json.dumps(row, separators=(",", ":")) + "\n" for row in rows]
        if sum(map(len, lines)) > MAX_BYTES:
            lines = lines[len(lines) // 2:]
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        tmp = path.with_name(path.name + ".tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.writelines(lines)
        os.replace(tmp, path)
    return True


def _append(path, entries, cap):
    """Append one JSON line per entry (0600), under _lock. Past `cap` bytes the older half goes: True when it did."""
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    with os.fdopen(fd, "a") as f:
        f.write("".join(json.dumps(entry, separators=(",", ":")) + "\n" for entry in entries))
    if path.stat().st_size <= cap:
        return False
    lines = path.read_text().splitlines(keepends=True)
    tmp = path.with_name(path.name + ".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.writelines(lines[len(lines) // 2:])
    os.replace(tmp, path)
    return True


def store(path, report, now=None, *, kind="scroll"):
    """Store a cleaned report. Invalid bodies return False; retries never create a second line for the same id."""
    now, path = time.time() if now is None else now, Path(path)
    if kind == "standby":  # no id to tell a retry by: its rows are stored again, and the reader counts them once
        rows = clean_standby(report, now)
        if rows is None:
            return False
        with _lock:
            _append(path, rows, STANDBY_MAX_BYTES)
        return True
    entry = clean_voice(report) if kind == "voice" else clean(report)
    if entry is None:
        return False
    entry = {"at": round(now, 3), **entry}
    if kind == "voice":
        return _store_voice(path, entry)
    global _recent_file
    with _lock:
        stamp = (path, _file_stamp(path))
        if stamp != _recent_file:
            _recent_ids.clear()
            _recent_ids.extend(e.get("id") for e in read(path)[-200:])
            _recent_file = stamp
        if entry.get("id") and entry["id"] in _recent_ids:
            return True
        if _append(path, [entry], MAX_BYTES):
            _recent_file = None  # reload retained rows after rotation
        else:
            _recent_ids.append(entry.get("id"))
            _recent_file = (path, _file_stamp(path))
    return True


def append_latency(path, row):
    """Append one voice-latency row (0600, trimmed to half past LATENCY_MAX_BYTES). True when written."""
    path = Path(path)
    line = (json.dumps(row, separators=(",", ":")) + "\n").encode()
    with _lock:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        try:
            if fcntl:
                fcntl.flock(fd, fcntl.LOCK_EX)  # other bridge processes; one write call keeps the line whole
            os.write(fd, line)
            if os.fstat(fd).st_size > LATENCY_MAX_BYTES:
                lines = path.read_bytes().splitlines(keepends=True)
                tmp = path.with_name(path.name + ".tmp")
                tfd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                with os.fdopen(tfd, "wb") as f:
                    f.writelines(lines[len(lines) // 2:])
                os.replace(tmp, path)
        finally:
            os.close(fd)  # also drops the lock
    return True


LATENCY_COLUMNS = (
    ("gateway_connected", "gw_conn"), ("prompt_submitted", "submitted"), ("first_event", "1st_evt"),
    ("first_reasoning", "reason"), ("first_tool_started", "tool"), ("first_text_delta", "text"),
    ("first_sentence_ready", "sentence"), ("speech_request_sent", "sp_sent"), ("speech_first_pcm", "sp_pcm"),
    ("phone_first_pcm_queued", "ph_queued"), ("phone_first_pcm_written", "ph_written"), ("turn_finished", "finished"),
)
LATENCY_GAPS = (
    ("request_received -> first_text_delta", "request_received", "first_text_delta"),
    ("first_text_delta -> first_sentence_ready", "first_text_delta", "first_sentence_ready"),
    ("first_sentence_ready -> speech_first_pcm", "first_sentence_ready", "speech_first_pcm"),
    ("speech_first_pcm -> phone_first_pcm_written", "speech_first_pcm", "phone_first_pcm_written"),
    ("request_received -> phone_first_pcm_written", "request_received", "phone_first_pcm_written"),
)


def _stage_ms(row, stage):
    value = (row.get("ms") or {}).get(stage)
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def _warm_cell(row):
    label = row.get("speech_warm")
    if label not in ("warmed", "skipped", "timeout", "unavailable", "pending"):
        return "-"
    ms = row.get("speech_warm_ms")
    return "%s %d" % (label, ms) if isinstance(ms, int) and not isinstance(ms, bool) else label


def _label_cell(row, key, allowed):
    """A fixed label from the row, or - for anything else (the row is read, never trusted)."""
    value = row.get(key)
    return value if isinstance(value, str) and value in allowed else "-"


def _unspoken_cell(row):
    """Why the reply was not spoken, or not to its end. ? is a reply without sound in a row older than these words."""
    why, chars = _label_cell(row, "speech_error", SPEECH_ERRORS), row.get("reply_chars")
    unheard = row.get("phone_pcm") == "none" and isinstance(chars, int) and chars > 0
    return "?" if why == "-" and unheard else why


def _draft_cell(row):
    """Voice drafts: used (with how many ms before the send its lean call started), mismatch, none, or -."""
    label = _label_cell(row, "draft", ("used", "mismatch", "none"))
    ms = row.get("draft_lead_ms")
    return "%s %d" % (label, ms) if label == "used" and isinstance(ms, int) and not isinstance(ms, bool) else label


LANE_LABELS = ("fast", "handoff", "agent", "shadow_fast", "shadow_handoff")


def render_latency(rows):
    """A plain table of the last LATENCY_SHOWN turns, then the median and worst of the main gaps."""
    rows = [r for r in rows if isinstance(r.get("ms"), dict)][-LATENCY_SHOWN:]
    if not rows:
        return "No voice latency rows yet. Send a spoken turn from the phone; the bridge writes one row per turn."
    head = ["started (UTC)"] + [name for _, name in LATENCY_COLUMNS]
    head += ["unspoken", "warm", "lane", "draft", "tools", "sent_ms", "hold_ms"]
    table = [head]
    for r in rows:
        start = str(r.get("started_at", "?")).replace("T", " ")[5:19]
        cells = [start] + [("-" if (v := _stage_ms(r, stage)) is None else str(v)) for stage, _ in LATENCY_COLUMNS]
        cells += [_unspoken_cell(r), _warm_cell(r), _label_cell(r, "lane", LANE_LABELS), _draft_cell(r), str(r.get("tools", "-")),
                  str(r.get("speech_end_to_send_ms", "-")), str(r.get("hold_ms", "-"))]
        table.append(cells)
    widths = [max(len(row[i]) for row in table) for i in range(len(head))]
    out = ["Voice turns, ms since the phone's send arrived (request_received = 0). - means the stage did not happen.", ""]
    out += ["  ".join(c.rjust(w) if i else c.ljust(w) for i, (c, w) in enumerate(zip(row, widths))) for row in table]
    out += ["", "Gaps over these %d turns (ms):" % len(rows)]
    label = max(len(name) for name, _, _ in LATENCY_GAPS)
    for name, a, b in LATENCY_GAPS:
        gaps = [y - x for r in rows if (x := _stage_ms(r, a)) is not None and (y := _stage_ms(r, b)) is not None]
        if gaps:
            out.append("  %s  median %d  worst %d  (n=%d)" % (name.ljust(label), statistics.median(gaps), max(gaps), len(gaps)))
        else:
            out.append("  %s  no data" % name.ljust(label))
    unspoken = Counter(cell for cell in map(_unspoken_cell, rows) if cell != "-")
    out += ["", "Replies not spoken, or cut short: " + (", ".join("%s %d" % n for n in unspoken.most_common()) or "none")]
    return "\n".join(out)


def read(path, since=0.0, key="at"):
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
        if isinstance(entry, dict) and entry.get(key, 0) >= since:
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


_ANSWERS = ("same", "click", "different")
_THIN = "not enough data"


def _tally(words):
    """{word: how often}, the commonest first."""
    return dict(sorted(Counter(words).items(), key=lambda item: (-item[1], item[0])))


def _middle(pairs):
    """The weighted median of (value, weight) pairs, or None."""
    pairs = sorted(pair for pair in pairs if pair[1] > 0)
    half, seen = sum(weight for _, weight in pairs) / 2, 0
    for value, weight in pairs:
        seen += weight
        if seen >= half:
            return value
    return None


def _ear_side(rows):
    answers = Counter(r.get("ans") for r in rows)
    diffs = _tally(word for r in rows for word in set(r.get("diffs", ())))
    return {**{word: answers[word] for word in _ANSWERS}, "diffs": diffs}


def _letters(code):
    """A code that is four letters packed into a number, as Core Audio's are, or the number."""
    text = code.to_bytes(4, "big") if type(code) is int and 0 <= code < 2 ** 32 else b""
    return text.decode("ascii") if _FOURCC.fullmatch(text.decode("latin-1")) and text.isascii() else code


def _interruptions(group):
    """Each time an arming lost the microphone, oldest first: what iOS said, what was tried and how it ended. Rows of
    version 1 carry no number, so there a pause begins one, and it is over once something shows that Standby listens."""
    found, numbered, now = [], {}, None

    def begin(row):
        found.append({"t": row["t"], "why": None, "said": [], "calls": [], "tries": [], "end": None, "end_t": None})
        return found[-1]

    for r in group:
        event = r["e"]
        n = r.get("n") if event in ("intr", "try", "pause", "resume") else None  # a stall's or a restart's is a count
        if n is not None:
            now = numbered[n] = numbered.get(n) or begin(r)
            now["t"] = min(now["t"], r["t"])
        elif event in ("beat", "wake") and r.get("state", "listening") in ("arming", "listening", "conversation"):
            now = None  # the microphone was back by then
        elif event == "pause" and r.get("why") in ("interrupted", "call") and now is None:
            now = begin(r)
        if now is None:
            continue
        if event == "pause" and r.get("why") == "needs_foreground":
            now.update(end="gave up", end_t=r["t"])
        elif event == "pause":
            now["why"] = now["why"] or r.get("why")
        elif event == "intr":
            now["said"].append(r)
        elif event == "try" or (event == "error" and r.get("at") == "resume"):
            now["calls"].append(r)
        elif event == "resume":
            now["tries"].append(r)
            if r.get("ok"):
                now.update(end="back", end_t=r["t"])
        if n is None and now["end"]:
            now = None
    for one in found:
        if any(r["e"] == "try" for r in one["calls"]):  # the error rows say less about the same calls
            one["calls"] = [r for r in one["calls"] if r["e"] == "try"]
    return found


def _calls(rows):
    """The calls of an interruption's tries by kind and answer, in the order they first came: how many, and how long."""
    out = {}
    for r in rows:
        said = "ok" if r.get("ok") else _letters(r.get("code"))
        one = out.setdefault((r.get("call"), said, r.get("domain")), {"count": 0, "ms": []})
        one["count"] += 1
        one["ms"] += [r["ms"]] if "ms" in r else []
    return [{"call": call, "said": said, "domain": domain, "count": one["count"],
             "ms": [min(one["ms"]), max(one["ms"])] if one["ms"] else None} for (call, said, domain), one in out.items()]


def _told(one, begun, armings):
    """One interruption as data. Times are seconds from its beginning."""
    start, tries, plan = one["t"], one["tries"], next((r for r in one["calls"] if "order" in r), None)
    later = next((t for t in armings if t > start), None)
    after = lambda t: None if t is None else t - start
    quiet = {"t", "e", "arm", "version", "build", "received", "n", "since"}
    return {
        "t": start, "armed_for_s": None if begun is None else start - begun, "why": one["why"],
        "said": [{"s": r["t"] - start, **{k: v for k, v in r.items() if k not in quiet}} for r in one["said"]],
        "tries": len(tries), "tried_s": [after(tries[0]["t"]), after(tries[-1]["t"])] if tries else None,
        "plan": {k: plan.get(k) for k in ("order", "starts", "deact")} if plan else None,
        "calls": _calls(one["calls"]), "end": one["end"], "end_s": after(one["end_t"]),
        "armed_again_s": after(later) if one["end"] != "back" else None,
    }


def summarize_standby(rows, since=0.0):
    """Totals over the Standby rows the phone wrote from `since` on. None means too little to say."""
    # A post whose answer got lost is sent, and stored, again. The same row counts once.
    rows = {json.dumps({k: v for k, v in r.items() if k != "received"}, sort_keys=True): r for r in rows}.values()
    rows = sorted(rows, key=lambda r: r["t"])
    of = {event: [r for r in rows if r["e"] == event] for event in _STANDBY_RULES[2]}
    groups = {}
    for r in rows:
        groups.setdefault(r["arm"], []).append(r)
    armings = armed = drop = drained = 0
    stage2, lost, starts = [], [], [r["t"] for r in of["arm"]]
    for group in groups.values():
        beats = [r for r in group if r["e"] == "beat"]
        begun = next((r["t"] for r in group if r["e"] == "arm"), None)
        if begun is None and not beats:
            continue  # the ear test's own id: nothing says Standby was armed
        # Without the arm row its beats still say how long it had been armed; without a disarm row (the app was killed,
        # or it is on now) it counts up to its last row.
        start = beats[0]["t"] - beats[0].get("up", 0) if begun is None else begun
        end = next((r["t"] for r in group if r["e"] == "disarm"), group[-1]["t"])
        armings += 1
        armed += max(0, end - max(start, since))
        lost += [_told(one, start, starts) for one in _interruptions(group)]
        before = begun
        for beat in beats:  # a beat's percentages cover the time since the beat before it
            if before is not None and "stage2_pct" in beat:
                stage2.append((beat["stage2_pct"], beat["t"] - before))
            before = beat["t"]
        levels = [r for r in beats if "batt" in r and "chg" in r]
        for a, b in zip(levels, levels[1:]):
            if not a["chg"] and not b["chg"] and b["batt"] <= a["batt"]:  # a rise is a charge between the two beats
                drop += a["batt"] - b["batt"]
                drained += b["t"] - a["t"]
    battery = {"pct_per_hour": round(3600 * drop / drained, 1) if drained else None, "hours": round(drained / 3600, 2)}
    if not drained:
        battery["note"] = _THIN
    covered = sum(seconds for _, seconds in stage2)
    worked = sum(r.get("ok") is True for r in of["resume"])
    errors = Counter((r.get("at", "unknown"), r.get("code"), r.get("fourcc")) for r in of["error"])
    ear = {}
    for r in of["ear"]:
        ear.setdefault((r.get("recipe", "unknown"), r.get("out", "unknown")), ([], []))[r.get("sham", False)].append(r)
    return {
        "rows": len(rows), "armings": armings, "last": rows[-1]["t"] if rows else None,
        "builds": sorted({"%s (%s)" % (r["version"], r["build"]) for r in rows}),
        "hours_armed": round(armed / 3600, 2),
        "wakes": {"count": len(of["wake"]), "sent": sum(r.get("sent") is True for r in of["wake"])},
        "pauses": _tally(r.get("why", "unknown") for r in of["pause"]),
        "resumes": {"attempts": len(of["resume"]), "ok": worked,
                    "success_pct": round(100 * worked / len(of["resume"]), 1) if of["resume"] else None},
        "battery": battery,
        "stage2_pct": round(sum(pct * seconds for pct, seconds in stage2) / covered, 1) if covered else None,
        # Weighted by looks: a silent hour reports 0 ms for its 0 looks.
        "look_ms": {p: _middle((r["look_ms_" + p], r.get("looks", 1)) for r in of["beat"] if "look_ms_" + p in r)
                    for p in ("p50", "p90")},
        "peak_mem_mb": max((r["mem_mb"] for r in of["beat"] if "mem_mb" in r), default=None),
        "errors": [{"at": at, "code": code, "fourcc": letters, "count": n}
                   for (at, code, letters), n in errors.most_common()],
        "stalls": len(of["stall"]), "restarts": len(of["restart"]),
        "interruptions": sorted(lost, key=lambda one: one["t"]),
        "ear": [{"recipe": recipe, "out": out, "real": _ear_side(sides[0]), "sham": _ear_side(sides[1])}
                for (recipe, out), sides in sorted(ear.items())],
    }


def _span(seconds):
    minutes, left = divmod(seconds, 60)
    if minutes >= 60:
        return "%d h %d min" % divmod(minutes, 60)
    return "%d min %d s" % (minutes, left) if minutes else "%d s" % left


INTERRUPTIONS_SHOWN = 12


def _said_line(r):
    """What iOS said at one moment, in both its ways, and what the app was doing then."""
    old = {"began": "began (%s)" % r.get("reason", "no reason"),
           "ended": "ended (%s)" % {True: "should resume", False: "no hint to resume"}.get(r.get("resume"), "no option")}
    new = {"inactive": "inactive (%s, %s)" % (r.get("src", "no source"), r.get("why", "no reason")),
           "recommendation": "recommendation (%s)" % r.get("rec", "none")}
    words = [old[r["old"]]] if "old" in r else []
    words += ["iOS 27: " + new[r["new"]]] if "new" in r else []
    words += ["the app was suspended"] if r.get("suspended") else []
    around = ["app " + r["app"]] if "app" in r else []
    around += ["other audio" if r["other"] else "no other audio"] if "other" in r else []
    around += ["%d s of background time" % r["left"]] if "left" in r and r["left"] < 999 else []
    return "%s: %s. %s" % (_span(r["s"]), ", ".join(words) or "nothing", ", ".join(around))


def _interruption_lines(one):
    ends = {"back": "Back after %s", "gave up": "Not back: gave up after %s", None: "No end in the log"}
    end = ends[one["end"]] % (() if one["end"] is None else _span(one["end_s"]))
    if one["armed_again_s"] is not None:
        end += ", armed again after %s" % _span(one["armed_again_s"])
    held = "" if one["armed_for_s"] is None else ", armed for %s" % _span(one["armed_for_s"])
    out = ["  %s%s: %s. %s." % (time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(one["t"])), held,
                                one["why"] or "microphone lost", end)]
    out += ["    iOS said at " + _said_line(r) for r in one["said"]] or ["    what iOS said: not in these rows"]
    if not one["tries"]:
        return out + ["    no try in these rows"]
    first, last = one["tried_s"]
    plan = one["plan"]
    how = " (%s, starts %s, deactivate %s)" % (plan["order"], plan["starts"], plan["deact"]) if plan else ""
    when = "at %s" % _span(first) if first == last else "from %s to %s" % (_span(first), _span(last))

    def call(c):
        name = "%s " % c["call"] if c["call"] else ""
        said = "ok" if c["said"] == "ok" else "'%s'" % c["said"] if isinstance(c["said"], str) else "error %s" % c["said"]
        spent = " in %s ms" % " to ".join("%d" % ms for ms in sorted(set(c["ms"]))) if c["ms"] else ""
        return "%s%s%s x%d%s" % (name, said, " (%s)" % c["domain"] if c["domain"] else "", c["count"], spent)
    calls = ", ".join(map(call, one["calls"]))
    if calls and not any(c["call"] for c in one["calls"]):
        # Version 1. Its rows do not name the call, and two equal ones in a second count once, so a number would be wrong.
        calls = "%s (these rows do not say which call)" % ", ".join(
            call({**c, "count": 0}).replace(" x0", "") for c in one["calls"])
    tries = "%d %s" % (one["tries"], "try" if one["tries"] == 1 else "tries")
    return out + ["    %s %s%s: %s" % (tries, when, how, calls or "worked")]


def render_standby(s):
    if not s["rows"]:
        return ("No Standby diagnostics yet. On the phone: Settings > Voice > Share voice diagnostics with your Mac, "
                "then turn on the wake phrase.")
    listed = lambda counts: ", ".join("%s %d" % item for item in counts.items()) or "none"
    several = lambda n, word: "%d %s%s" % (n, word, "" if n == 1 else "s")

    def answers(side):
        if not any(side[word] for word in _ANSWERS):
            return "none"
        text = listed({word: side[word] for word in _ANSWERS})
        return "%s (%s)" % (text, listed(side["diffs"])) if side["diffs"] else text

    wakes, resumes, battery, look = s["wakes"], s["resumes"], s["battery"], s["look_ms"]
    named = lambda e: e["fourcc"] or ("without a code" if e["code"] is None else e["code"])
    errors = ", ".join("%s %s x%d" % (e["at"], named(e), e["count"]) for e in s["errors"]) or "none"
    lines = [
        ("hours armed", "%.2f" % s["hours_armed"]),
        ("wakes", "%d, %d followed by a message" % (wakes["count"], wakes["sent"])),
        ("pauses", listed(s["pauses"])),
        ("resume attempts", "%d, %d worked (%s%%)" % (resumes["attempts"], resumes["ok"], resumes["success_pct"])
         if resumes["attempts"] else "none"),
        ("battery", _THIN if battery["pct_per_hour"] is None else
         "%s%% per hour, over %.2f h off the charger" % (battery["pct_per_hour"], battery["hours"])),
        ("stage 2", _THIN if s["stage2_pct"] is None else "%s%% of the time" % s["stage2_pct"]),
        ("look time", _THIN if None in look.values() else "p50 %g ms, p90 %g ms" % (look["p50"], look["p90"])),
        ("peak memory", _THIN if s["peak_mem_mb"] is None else "%g MB" % s["peak_mem_mb"]),
        ("errors", "%s; %s, %s" % (errors, several(s["stalls"], "stall"), several(s["restarts"], "restart"))),
    ]
    out = ["Standby: %s, %s, last %s, Prometheus %s" % (
        several(s["armings"], "arming"), several(s["rows"], "row"),
        time.strftime("%Y-%m-%d %H:%M", time.localtime(s["last"])), ", ".join(s["builds"]))]
    out += ["  %-16s %s" % line for line in lines]
    if s["interruptions"]:
        shown = s["interruptions"][-INTERRUPTIONS_SHOWN:]
        rest = len(s["interruptions"]) - len(shown)
        out += ["", "Interruptions" + (" (the last %d, %d before them)" % (len(shown), rest) if rest else "")]
        out += [line for one in shown for line in _interruption_lines(one)]
    if s["ear"]:
        out += ["", "Ear test answers (sham: nothing was changed)"]
        out += ["  %s, %s: %s | sham: %s" % (e["recipe"], e["out"], answers(e["real"]), answers(e["sham"]))
                for e in s["ear"]]
    return "\n".join(out)


def _started(row):
    try:
        return datetime.fromisoformat(str(row["started_at"]).replace("Z", "+00:00"))
    except (KeyError, ValueError):
        return None


def default_path(kind="scroll"):
    from hm_project import _state_dir
    return _state_dir() / "diagnostics" / (kind + ".jsonl")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--days", type=float, default=30)
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--path", default=None)
    parser.add_argument("--kind", choices=("scroll", "voice", "voice-latency", "standby"), default="scroll")
    args = parser.parse_args(argv)
    if args.kind == "voice-latency":
        rows = read(args.path or default_path(args.kind))  # rows carry started_at, not a numeric time
        cutoff = datetime.now(timezone.utc) - timedelta(days=args.days)
        rows = [r for r in rows if _started(r) is None or _started(r) >= cutoff]
        print(json.dumps(rows[-LATENCY_SHOWN:], indent=2) if args.json else render_latency(rows))
        return 0
    if args.kind == "standby":
        since = time.time() - args.days * 86400
        summary = summarize_standby(read(args.path or default_path(args.kind), since, "t"), since)
        print(json.dumps(summary, indent=2) if args.json else render_standby(summary))
        return 0
    entries = read(args.path or default_path(args.kind), time.time() - args.days * 86400)
    if args.kind == "voice":
        if args.json:
            print(json.dumps(entries, indent=2))
        elif entries:
            for entry in entries:
                print(json.dumps(entry, separators=(",", ":")))
        else:
            print("No voice diagnostics yet. On the phone: Settings > Voice > Share voice diagnostics with your Mac.")
        return 0
    rows = summarize(entries)
    print(json.dumps(rows, indent=2) if args.json else render(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())
