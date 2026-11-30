"""Tier 1 of universal media: a digest of every video and audio file the phone sends, built on this computer.

A model that can't watch video (most of them) still has to answer "what happens at 4:20 and what URL is on screen?".
So for each video or audio file the bridge builds a folder, keyed by the file's SHA-256 and reused forever:

    status.json      what is done, what is running, progress (the phone shows it while it waits)
    probe.json       duration, size, fps (variable frame rate aware), rotation, HDR/Dolby Vision, codecs, tracks
    transcript.json  speech with segment and word timestamps (+ transcript.vtt, transcript.txt), language
    scenes.json      the key frames: a new one whenever the picture really changes, plus a floor in time
    frames/          those frames as JPEGs (HDR tone mapped, rotation applied), long edge up to 1920 px
    ocr.json         on-screen text of every key frame (Apple Vision on a Mac, tesseract elsewhere)
    sheets/          3x3 contact sheets with each frame's real time burned in; overview/ for long videos
    watch/           a small copy of the video (720p, low frame rate) a video model's tool can take whole
    digest.md        one page: facts, a merged timeline of screen text and speech, and how to drill down

Work starts the moment an upload's checksum verifies (often before the message is sent) and runs in the
background; the turn waits for it a bounded time (bridge_media_plan) and the agent can drill down afterwards with
hm_media.py. Nothing leaves this computer: transcription is local (mlx-whisper, faster-whisper, whisper.cpp or
openai-whisper) and only falls back to the profile's own configured speech-to-text when none is installed.

Ideas ported, with thanks, from two MIT-licensed projects (see THIRD_PARTY_NOTICES.md):
- LaloHao/video-context: key frames as "scene change OR a time floor" in one decode pass with a tiny grey copy for
  deduplication; OCR line cleaning; an exact "screen at time t" cached beside the digest.
- tlq5l/agentic-video: contact-sheet badges, the "same picture" gate (changed pixels judged at a luma step of 24,
  above codec noise), avg_frame_rate over r_frame_rate, transcript search scoring.
"""
from __future__ import annotations

import glob
import json
import math
import os
import re
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path

VERSION = 1
FRAME_EDGE = 1920        # long edge of a stored key frame: URLs in a 4K screen recording stay readable for OCR
SHEET_CELL = 520         # 3 cells wide = 1560 px, inside Claude's 1568 px edge so a sheet is never resized
MAX_FRAMES = 400         # key frames kept per video, however long
OVERVIEW_CELLS = 36      # four overview sheets cover the whole of a long video
WATCH_PART_SECONDS = 15 * 60
WATCH_PART_BYTES = 30 * 1024 * 1024   # under Hermes video_analyze's 50 MB base64 cap with room to spare
LUMA_STEP = 24           # a pixel "changed" when its grey level moves more than codec noise (agentic-video)

VIDEO_EXT = {".mp4", ".mov", ".m4v", ".mkv", ".webm", ".avi", ".mpg", ".mpeg", ".3gp", ".mts", ".m2ts", ".ts",
             ".wmv", ".flv", ".ogv", ".hevc", ".qt"}
AUDIO_EXT = {".m4a", ".mp3", ".wav", ".aac", ".caf", ".ogg", ".oga", ".opus", ".flac", ".amr", ".aiff", ".aif",
             ".wma", ".alac", ".m4b", ".mka", ".weba"}

STEPS_VIDEO = ("probe", "transcript", "frames", "ocr", "sheets", "watch", "digest")
STEPS_AUDIO = ("probe", "transcript", "watch", "digest")
STEPS_FILE = ("extract", "ocr", "digest")
WEIGHTS = {"probe": 2, "transcript": 40, "frames": 25, "ocr": 15, "sheets": 4, "watch": 10, "digest": 4,
           "extract": 80}
LABELS = {"extract": "reading", "probe": "reading", "transcript": "transcript", "frames": "key frames", "ocr": "screen text",
          "sheets": "contact sheets", "watch": "video copy", "digest": "summary"}


# ---------------------------------------------------------------- where things live and which tools exist

def state_dir() -> Path:
    env = os.environ.get("HERMES_MOBILE_STATE_DIR")
    if env:
        return Path(env)
    return Path(os.environ.get("HERMES_HOME") or Path.home() / ".hermes") / "mobile"


def cache_root() -> Path:
    root = Path(os.environ.get("HM_MEDIA_DIGESTS") or state_dir() / "media-digests")
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    return root


def digest_dir(sha: str) -> Path:
    if not re.fullmatch(r"[0-9a-f]{64}", sha or ""):
        raise ValueError("not a sha256")
    return cache_root() / sha


_TOOLS: dict = {}


def tool(name: str):
    """A media tool by name. launchd hands the bridge a short PATH, so the usual install places are tried too."""
    if name in _TOOLS:
        return _TOOLS[name]
    found = shutil.which(name)
    if not found:
        exe = name + (".exe" if os.name == "nt" else "")
        places = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", str(Path.home() / ".local" / "bin")]
        places += sorted(glob.glob(str(Path.home() / ".hermes" / "tools" / "ffmpeg-*")), reverse=True)
        if name in ("mlx_whisper", "whisper"):
            places += sorted(glob.glob(str(Path.home() / ".pyenv" / "versions" / "*" / "bin")), reverse=True)
        for place in places:
            candidate = Path(place) / exe
            if candidate.is_file() and os.access(candidate, os.X_OK):
                found = str(candidate)
                break
    _TOOLS[name] = found
    return found


def _ffmpeg_filters() -> set:
    if "_filters" not in _TOOLS:
        names = set()
        try:
            out = subprocess.run([tool("ffmpeg"), "-hide_banner", "-filters"], capture_output=True, text=True,
                                 timeout=20).stdout
            names = {line.split()[1] for line in out.splitlines() if len(line.split()) > 2 and line.startswith(" ")}
        except Exception:
            pass
        _TOOLS["_filters"] = names
    return _TOOLS["_filters"]


HELPER_SOURCE = Path(__file__).resolve().parent / "media_helper.swift"
_HELPER_LOCK = threading.Lock()


def helper():
    """The compiled macOS helper (Apple Vision OCR, AVFoundation frames), built once per source version."""
    if sys.platform != "darwin" or os.environ.get("HM_MEDIA_NO_HELPER"):
        return None
    with _HELPER_LOCK:
        if "_helper" in _TOOLS:
            return _TOOLS["_helper"]
        found = None
        try:
            import hashlib
            source = HELPER_SOURCE.read_bytes()
            tag = hashlib.sha256(source).hexdigest()[:12]
            target = cache_root() / ".bin" / ("media_helper-" + tag)
            if not target.is_file():
                swiftc = tool("swiftc") or "/usr/bin/swiftc"
                target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                tmp = target.with_suffix(".building")
                subprocess.run([swiftc, "-O", str(HELPER_SOURCE), "-o", str(tmp)], check=True,
                               capture_output=True, timeout=300)
                os.replace(tmp, target)
            if subprocess.run([str(target), "version"], capture_output=True, timeout=20).returncode == 0:
                found = str(target)
        except Exception:
            found = None
        _TOOLS["_helper"] = found
        return found


# ---------------------------------------------------------------- small utilities

def clock(seconds) -> str:
    """4:20, 1:02:03 or 0:07.5 style times."""
    if seconds is None:
        return "?"
    seconds = max(0.0, float(seconds))
    whole = int(seconds)
    h, m, s = whole // 3600, whole // 60 % 60, whole % 60
    return "%d:%02d:%02d" % (h, m, s) if h else "%d:%02d" % (m, s)


def parse_time(text) -> float:
    """'4:20', '1:02:03.5', '260', '260.5s', '4m20s' -> seconds."""
    text = str(text).strip().lower()
    m = re.fullmatch(r"(?:(\d+)h)?\s*(?:(\d+)m)?\s*(?:(\d+(?:\.\d+)?)s)?", text)
    if m and any(m.groups()):
        h, mi, s = m.groups()
        return int(h or 0) * 3600 + int(mi or 0) * 60 + float(s or 0)
    parts = text.rstrip("s").split(":")
    try:
        value = 0.0
        for part in parts:
            value = value * 60 + float(part)
        return value
    except ValueError:
        raise ValueError("not a time: %r" % text) from None


def _write_json(path: Path, data):
    """Atomic: a unique temporary file per write, because several threads write status.json (the build, ensure(),
    export()). A shared ".tmp" name let one writer rename another's file away mid-write."""
    tmp = path.with_name("%s.%d.%d.%s.tmp" % (path.name, os.getpid(), threading.get_ident(), os.urandom(4).hex()))
    try:
        tmp.write_text(json.dumps(data, indent=1, ensure_ascii=False))
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


def _read_json(path: Path, default=None):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return default


def _run(args, timeout=None, **kw):
    return subprocess.run(args, capture_output=True, text=True, timeout=timeout, **kw)


FILE_KINDS = ("document", "archive", "model3d", "bio", "data", "image")
KIND_WORDS = {"document": "document", "archive": "archive", "model3d": "3D model", "bio": "file", "data": "data file",
              "image": "image", "video": "video", "audio": "audio"}
WORKER = Path(__file__).resolve().parent / "fileworks" / "digest_worker.py"


def _worker_kinds():
    """The worker's extension table, read without importing anything heavy (it only imports the stdlib)."""
    if "_kinds" not in _TOOLS:
        try:
            sys.path.insert(0, str(WORKER.parent))
            import digest_worker
            _TOOLS["_kinds"] = digest_worker.kind_of
        except Exception:
            _TOOLS["_kinds"] = lambda path: None
        finally:
            if sys.path and sys.path[0] == str(WORKER.parent):
                sys.path.pop(0)
    return _TOOLS["_kinds"]


def fileworks():
    """The fileworks environment's Python (Bridge/fileworks/install.sh), or None. Every non-media digest runs in it,
    never in Hermes's own environment."""
    if "_fileworks" not in _TOOLS:
        # The venv's own interpreter first (run with -E and a clean environment, see _build_file); the shim on PATH
        # is for people and agents. FILEWORKS_HOME moves the environment, as install.sh / install.ps1 allow.
        root = Path(os.environ.get("FILEWORKS_HOME") or Path.home() / ".local" / "share" / "fileworks")
        candidates = [os.environ.get("HM_FILEWORKS_PYTHON"), root / "venv" / "bin" / "python",
                      root / "venv" / "Scripts" / "python.exe", tool("fileworks-python")]
        found = next((str(c) for c in candidates if c and Path(c).is_file()), None)
        _TOOLS["_fileworks"] = found if found and WORKER.is_file() else None
    return _TOOLS["_fileworks"]


def classify(path, mime=None):
    """'video' or 'audio' (ffprobe decides later), else the fileworks kind ('document', 'archive', 'model3d', 'bio',
    'data', 'image') when the fileworks environment is installed, else None."""
    mime = str(mime or "").lower()
    ext = Path(str(path)).suffix.lower()
    if mime.startswith("video/") or ext in VIDEO_EXT:
        return "video"
    if mime.startswith("audio/") or ext in AUDIO_EXT:
        return "audio"
    if fileworks() is None:
        return None
    kind = _worker_kinds()(Path(str(path)))
    if kind is None and mime.startswith("image/"):
        kind = "image"
    return kind


# ---------------------------------------------------------------- probe

def _ratio(text):
    try:
        n, _, d = str(text or "").partition("/")
        n, d = float(n), float(d or 1)
        return n / d if d else 0.0
    except ValueError:
        return 0.0


def _rotation(stream):
    for side in stream.get("side_data_list") or []:
        if "rotation" in side:
            try:
                return int(round(float(side["rotation"]))) % 360
            except (TypeError, ValueError):
                pass
    try:
        return int((stream.get("tags") or {}).get("rotate") or 0) % 360
    except ValueError:
        return 0


def _vfr(path, stream_index, timeout=60):
    """Whether frame timing really varies: the spread of the first ~600 frame durations, from packet PTS."""
    try:
        out = _run([tool("ffprobe"), "-v", "error", "-select_streams", "v:0", "-read_intervals", "%+120",
                    "-show_entries", "packet=pts_time", "-of", "csv=p=0", str(path)], timeout=timeout).stdout
        pts = sorted(float(x) for x in out.split() if re.fullmatch(r"-?\d+(\.\d+)?", x.strip(",")))[:600]
    except Exception:
        return None
    if len(pts) < 8:
        return None
    gaps = [b - a for a, b in zip(pts, pts[1:]) if b > a]
    if not gaps:
        return None
    mean = sum(gaps) / len(gaps)
    spread = (sum((g - mean) ** 2 for g in gaps) / len(gaps)) ** 0.5
    return spread > 0.1 * mean


def probe(path) -> dict:
    """Everything worth knowing about a media file before decoding it. Raises ValueError for an unreadable one."""
    path = Path(path)
    size = path.stat().st_size
    if size == 0:
        raise ValueError("The file is empty (0 bytes).")
    ffprobe = tool("ffprobe")
    if not ffprobe:
        raise ValueError("ffprobe is not installed on this computer.")
    done = _run([ffprobe, "-v", "error", "-print_format", "json", "-show_streams", "-show_format", str(path)],
                timeout=120)
    info = _read_json_text(done.stdout)
    streams = info.get("streams") or []
    if not streams:
        err = (done.stderr or "").replace(str(path), "the file")
        if "moov atom not found" in err:
            raise ValueError("The file is cut off: its index (moov atom) is missing, usually because the upload "
                             "or recording stopped early. Send it again.")
        reason = err.strip().splitlines()[-1].split(": ", 1)[-1] if err.strip() else "unknown format"
        raise ValueError("No audio or video could be read from the file (%s)." % reason[:120])
    fmt = info.get("format") or {}
    videos = [s for s in streams if s.get("codec_type") == "video"
              and not (s.get("disposition") or {}).get("attached_pic")]
    audios = [s for s in streams if s.get("codec_type") == "audio"]
    try:
        duration = float(fmt.get("duration") or 0)
    except ValueError:
        duration = 0.0
    if not duration:
        for s in videos + audios:
            try:
                duration = max(duration, float(s.get("duration") or 0))
            except ValueError:
                pass
    facts = {"size": size, "container": fmt.get("format_name"), "duration": round(duration, 3),
             "bit_rate": int(fmt.get("bit_rate") or 0) or None, "video": None, "audio": [], "other_tracks": [],
             "notes": []}
    try:
        facts["start_time"] = float(fmt.get("start_time") or 0)
    except ValueError:
        facts["start_time"] = 0.0
    if videos:
        v = videos[0]
        rotation = _rotation(v)
        width, height = v.get("width") or 0, v.get("height") or 0
        display = (height, width) if rotation in (90, 270) else (width, height)
        avg, real = _ratio(v.get("avg_frame_rate")), _ratio(v.get("r_frame_rate"))
        transfer = str(v.get("color_transfer") or "")
        side = [str(s.get("side_data_type") or "") for s in v.get("side_data_list") or []]
        tag = str(v.get("codec_tag_string") or "")
        dolby = any("dovi" in s.lower() or "dolby" in s.lower() for s in side) or tag in ("dvh1", "dvhe", "dva1", "dvav")
        hdr = "PQ (HDR10)" if transfer == "smpte2084" else "HLG" if transfer == "arib-std-b67" else None
        if dolby:
            hdr = "Dolby Vision" + (" with %s" % hdr if hdr else "")
        pix = str(v.get("pix_fmt") or "")
        depth = int(v.get("bits_per_raw_sample") or 0) or (10 if "10" in pix else 12 if "12" in pix else 8)
        stereo = any("stereo" in s.lower() for s in side) or "multiview" in str(v.get("profile") or "").lower() or (
            isinstance(v.get("view_ids_available"), list) and len(v["view_ids_available"]) > 1)
        vfr = _vfr(path, v.get("index"))
        if vfr is None:
            vfr = bool(avg and real and abs(avg - real) / max(avg, real) > 0.02)
        facts["video"] = {"codec": v.get("codec_name"), "profile": v.get("profile"), "width": width, "height": height,
                          "display_width": display[0], "display_height": display[1], "rotation": rotation,
                          "fps": round(avg or real, 3), "variable_frame_rate": bool(vfr), "pix_fmt": pix,
                          "bit_depth": depth, "hdr": hdr, "color_transfer": transfer or None, "stereo": bool(stereo),
                          "frames": int(v.get("nb_frames") or 0) or None}
        if rotation:
            facts["notes"].append("rotated %d degrees by its display matrix (frames are shown upright)" % rotation)
        if vfr:
            facts["notes"].append("variable frame rate (times come from each frame's timestamp, not its index)")
        if hdr:
            facts["notes"].append("%s %d-bit HDR" % (hdr, depth))
        if stereo:
            facts["notes"].append("spatial video (two eye views); frames show the primary view")
        for n, extra in enumerate(videos[1:], 2):
            facts["other_tracks"].append("video track %d (%s %sx%s)" % (n, extra.get("codec_name"), extra.get("width"),
                                                                         extra.get("height")))
    for a in audios:
        facts["audio"].append({"codec": a.get("codec_name"), "channels": a.get("channels"),
                               "sample_rate": int(a.get("sample_rate") or 0) or None,
                               "language": (a.get("tags") or {}).get("language")})
    data = [s for s in streams if s.get("codec_type") in ("data", "subtitle")]
    if data:
        names = sorted({str((s.get("tags") or {}).get("handler_name") or s.get("codec_tag_string") or "data").strip()
                        for s in data})
        facts["other_tracks"].append("%d timed metadata/subtitle track%s (%s)" % (len(data), "" if len(data) == 1 else "s",
                                                                                  ", ".join(names)))
        if any("cinematic" in n.lower() or "disparity" in n.lower() for n in names):
            facts["notes"].append("iPhone Cinematic mode (focus and depth tracks)")
    facts["kind"] = "video" if videos else "audio" if audios else None
    if facts["kind"] is None:
        raise ValueError("The file has no audio or video tracks.")
    return facts


def _read_json_text(text):
    try:
        return json.loads(text or "{}")
    except ValueError:
        return {}


# ---------------------------------------------------------------- the job

class Job:
    """One digest being built. Status lives in status.json so another process (hm_media.py) can follow it."""

    def __init__(self, sha, directory, source, name, kind):
        self.sha, self.dir, self.source, self.name, self.kind = sha, Path(directory), Path(source), name, kind
        self.lock = threading.Lock()
        self.progress = {}
        self.status = _read_json(self.dir / "status.json", {}) or {}

    def save(self, **changes):
        with self.lock:
            self.status.update(changes)
            self.status["updated"] = time.time()
            # Other callers write these to status.json while the build runs (ensure: sources, names, used;
            # export: exports). Merge rather than overwrite them with this thread's older copy.
            disk = _read_json(self.dir / "status.json", {}) or {}
            for key in ("exports", "sources", "names"):
                merged = list(self.status.get(key) or [])
                merged += [x for x in disk.get(key) or [] if x not in merged]
                self.status[key] = merged
            self.status["used"] = max(self.status.get("used") or 0, disk.get("used") or 0)
            steps = self.status.get("steps") or {}
            total = sum(WEIGHTS[s] for s in steps if steps[s] != "skipped") or 1
            done = sum(WEIGHTS[s] * (1.0 if steps[s] in ("done", "failed") else self.progress.get(s, 0.0))
                       for s in steps if steps[s] != "skipped")
            self.status["percent"] = int(100 * done / total)
            running = [s for s in steps if steps[s] == "running"]
            self.status["step"] = running[0] if running else None
            self.status["label"] = label(self.status)
            _write_json(self.dir / "status.json", self.status)

    def step(self, name, state, **extra):
        with self.lock:
            self.status.setdefault("steps", {})[name] = state
            if state == "running":
                self.progress[name] = 0.0
                self.started_at = getattr(self, "started_at", {})
                self.started_at[name] = time.monotonic()
            elif name in getattr(self, "started_at", {}):
                self.status.setdefault("seconds", {})[name] = round(time.monotonic() - self.started_at.pop(name), 2)
        self.save(**extra)
        if state in ("done", "skipped", "failed"):
            _sync_exports(self)

    def tick(self, name, fraction):
        fraction = max(0.0, min(1.0, fraction))
        if fraction - self.progress.get(name, 0.0) >= 0.02 or fraction >= 1.0:
            self.progress[name] = fraction
            self.save()

    def note(self, text):
        with self.lock:
            notes = self.status.setdefault("notes", [])
            if text not in notes:
                notes.append(text)


def label(status) -> str:
    """What the phone shows while it waits: 'Preparing video: transcript 40%'."""
    kind = KIND_WORDS.get(status.get("kind"), status.get("kind") or "media")
    if status.get("state") == "done":
        return "Prepared %s" % kind
    if status.get("state") == "failed":
        return "Couldn't prepare the %s" % kind
    running = [LABELS.get(s, s) for s, state in (status.get("steps") or {}).items() if state == "running"]
    return "Preparing %s: %s %d%%" % (kind, ", ".join(running[:2]) or "starting", status.get("percent") or 0)


_JOBS: dict = {}
_GUARD = threading.Lock()
_SLOTS = threading.BoundedSemaphore(int(os.environ.get("HM_MEDIA_PARALLEL") or 2))


def ensure(path, sha=None, name=None, mime=None, start=True, captions=None):
    """Make sure a digest exists or is being built for this file. Returns its folder, or None for a file that is not
    audio or video. Cheap when the digest is already there (a re-send of the same file is a cache hit)."""
    kind = classify(path, mime)
    if kind is None:
        return None
    path = Path(path)
    if sha is None:
        import hashlib
        h = hashlib.sha256()
        with open(path, "rb") as f:
            for block in iter(lambda: f.read(4 * 1024 * 1024), b""):
                h.update(block)
        sha = h.hexdigest()
    directory = digest_dir(sha)
    with _GUARD:
        directory.mkdir(mode=0o700, exist_ok=True)
        status = _read_json(directory / "status.json", {}) or {}
        sources = [s for s in status.get("sources") or [] if s != str(path)]
        status["sources"] = [str(path)] + sources[:8]
        status["used"] = time.time()
        if captions:
            status["captions"] = str(captions)  # a link's own subtitles: the transcript, instead of whisper
        if name:
            status.setdefault("names", [])
            if name not in status["names"]:
                status["names"].append(name)
        _write_json(directory / "status.json", status)
        # Finished is final, except a failure that wasn't the file's fault, or steps that failed (a source that
        # vanished mid-build), which get one more try.
        failed_steps = status.get("state") == "done" and status.get("failed_steps") and not status.get("rebuilt")
        current = status.get("version") == VERSION and not failed_steps and (
            status.get("state") == "done" or status.get("state") == "failed" and not status.get("retry"))
        live = sha in _JOBS and _JOBS[sha].is_alive()
        if start and not current and not live:
            job = Job(sha, directory, path, name or path.name, kind)
            thread = threading.Thread(target=_build, args=(job,), name="digest-" + sha[:8], daemon=True)
            _JOBS[sha] = thread
            thread.start()
    return directory


def status(directory) -> dict:
    return _read_json(Path(directory) / "status.json", {}) or {}


def ready(directory) -> bool:
    s = status(directory)
    return s.get("version") == VERSION and s.get("state") in ("done", "failed")


def wait(directory, timeout, on_progress=None, poll=0.5):
    """Block until the digest is finished or `timeout` seconds pass. on_progress(label) on each new label."""
    deadline = time.monotonic() + max(0.0, timeout)
    last = None
    while True:
        s = status(directory)
        if s.get("label") != last and on_progress and s.get("label"):
            last = s["label"]
            on_progress(last)
        if s.get("version") == VERSION and s.get("state") in ("done", "failed"):
            return s
        if time.monotonic() >= deadline:
            return s
        time.sleep(poll)


def source_of(directory):
    """The first original file of this digest that still exists (uploads expire, attachments are kept 30 days)."""
    for candidate in status(directory).get("sources") or []:
        if Path(candidate).is_file():
            return Path(candidate)
    return None


def _build(job: Job):
    with _SLOTS:
        try:
            _build_inner(job)
        except Exception as exc:  # never kill the bridge; the digest records what broke
            # Not the file's fault (it vanished mid-build, a disk or tool error): the next ensure() tries again.
            job.save(state="failed", retry=True, error="%s: %s" % (type(exc).__name__, str(exc)[:300]),
                     finished=time.time())
        finally:
            _sync_exports(job)


def _build_inner(job: Job):
    previous = job.status
    steps = STEPS_VIDEO if job.kind == "video" else STEPS_AUDIO if job.kind == "audio" else STEPS_FILE
    job.status = {"version": VERSION, "sha": job.sha, "name": job.name, "kind": job.kind, "state": "running",
                  "steps": {s: "pending" for s in steps}, "notes": [], "error": None, "started": time.time(),
                  "sources": previous.get("sources") or [str(job.source)], "names": previous.get("names") or [],
                  "exports": previous.get("exports") or [], "used": previous.get("used") or time.time(),
                  "python": sys.executable, "tools": str(Path(__file__).resolve().parent),
                  "rebuilt": bool(previous.get("failed_steps") or previous.get("retry")),
                  "captions": previous.get("captions")}
    if job.kind in FILE_KINDS:
        return _build_file(job)
    job.step("probe", "running")
    try:
        facts = probe(job.source)
    except FileNotFoundError:
        raise
    except ValueError as exc:
        job.step("probe", "failed")
        for s in steps[1:]:
            job.status["steps"][s] = "skipped"
        job.save(state="failed", error=str(exc), finished=time.time())
        _write_markdown(job, {"error": str(exc)})
        return
    _write_json(job.dir / "probe.json", facts)
    for text in facts.get("notes") or []:
        job.note(text)
    if facts["kind"] == "audio" and job.kind == "video":
        job.kind = "audio"
        job.status["kind"] = "audio"
        for s in ("frames", "ocr", "sheets", "watch"):
            job.status["steps"][s] = "skipped"
        job.note("no picture: this is an audio-only file in a video container")
    job.step("probe", "done")

    threads = []
    if facts.get("audio"):
        threads.append(threading.Thread(target=_guarded, args=(job, "transcript", _transcript_step, facts)))
    else:
        job.step("transcript", "skipped")
        job.note("no audio track")
    for t in threads:
        t.start()
    if job.kind == "video":
        for name, fn in (("frames", _frames_step), ("ocr", _ocr_step), ("sheets", _sheets_step),
                         ("watch", _watch_step)):
            if job.status["steps"].get(name) == "skipped":
                continue
            if name != "frames" and job.status["steps"].get("frames") != "done" and name != "watch":
                job.step(name, "skipped")
                continue
            _guarded(job, name, fn, facts)
    if job.kind == "audio" and job.status["steps"].get("watch") != "skipped":
        _guarded(job, "watch", _listen_step, facts)
    for t in threads:
        t.join()
    job.step("digest", "running")
    _write_markdown(job, facts)
    job.step("digest", "done")
    failed = [s for s, state in job.status["steps"].items() if state == "failed"]
    job.save(state="done", finished=time.time(), failed_steps=failed)


def _guarded(job, name, fn, facts):
    job.step(name, "running")
    try:
        result = fn(job, facts)
        job.step(name, "skipped" if result == "skipped" else "done")
    except Exception as exc:
        job.note("%s failed: %s" % (LABELS.get(name, name), str(exc)[:200]))
        job.step(name, "failed")


# ---------------------------------------------------------------- transcript

HALLUCINATIONS = {"thank you.", "thank you", "thanks for watching!", "thanks for watching.", "you", "bye.", "bye",
                  "subtitles by the amara.org community", ".", "...", "[music]", "(music)"}


def _audio_wav(job, facts) -> Path:
    """16 kHz mono PCM of the first audio track: what every speech engine wants, and a decode check."""
    wav = job.dir / ".audio.wav"
    cmd = [tool("ffmpeg"), "-nostdin", "-v", "error", "-y", "-err_detect", "ignore_err", "-i", str(job.source),
           "-map", "0:a:0", "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", "-progress", "pipe:1", str(wav)]
    duration = facts.get("duration") or 0
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    with proc.stdout:
        for line in proc.stdout:
            if line.startswith("out_time_us=") and duration:
                try:
                    job.tick("transcript", 0.1 * int(line.split("=", 1)[1]) / 1e6 / duration)
                except ValueError:
                    pass
    proc.wait()
    if not wav.is_file() or wav.stat().st_size <= 44:
        raise RuntimeError("the audio track could not be decoded")
    return wav


QUIET_DB = -45.0


def _loudness(wav):
    """(seconds of audio, share of 100 ms windows above QUIET_DB, loudest window in dBFS, dB per 100 ms window)."""
    import numpy as np
    data = np.fromfile(wav, dtype="<i2", offset=44).astype(np.float32) / 32768.0
    if data.size == 0:
        return 0.0, 0.0, -120.0, []
    window = 1600
    n = max(1, data.size // window)
    frames = data[: n * window].reshape(n, window) if data.size >= window else data.reshape(1, -1)
    db = 20 * np.log10(np.sqrt((frames ** 2).mean(axis=1) + 1e-12))
    return data.size / 16000.0, float((db > QUIET_DB).mean()), float(db.max()), [round(float(x), 1) for x in db]


def speech_regions(db, gap=1.2, pad=0.4, shortest=0.25, most=400):
    """Stretches where something is audible, as [(start, end)] seconds, from dB per 100 ms. Whisper is only run on
    these: on long silences it invents "Thank you." and burns minutes on temperature fallbacks."""
    regions, start = [], None
    for k, level in enumerate(list(db) + [-120.0]):
        if level > QUIET_DB and start is None:
            start = k
        elif level <= QUIET_DB and start is not None:
            regions.append([start / 10.0, k / 10.0])
            start = None
    regions = [r for r in regions if r[1] - r[0] >= shortest]
    merged = []
    for r in regions:
        if merged and r[0] - merged[-1][1] <= gap:
            merged[-1][1] = r[1]
        else:
            merged.append(r)
    while len(merged) > most:  # join across the smallest silences until the list is short enough
        k = min(range(len(merged) - 1), key=lambda i: merged[i + 1][0] - merged[i][1])
        merged[k][1] = merged.pop(k + 1)[1]
    end = len(db) / 10.0
    return [(round(max(0.0, a - pad), 2), round(min(end, b + pad), 2)) for a, b in merged]


def _clip_arg(regions, seconds):
    """Whisper's --clip-timestamps value, or None when gating would not help (mostly sound, or nothing)."""
    covered = sum(b - a for a, b in regions)
    if not regions or covered > 0.7 * max(seconds, 1):
        return None
    return ",".join("%.2f,%.2f" % (a, b) for a, b in regions)


def _whisper_model():
    override = os.environ.get("HM_WHISPER_MODEL")
    if override:
        return override, False
    hub = Path(os.environ.get("HF_HOME") or Path.home() / ".cache" / "huggingface") / "hub"
    for repo in ("mlx-community/whisper-large-v3-turbo", "mlx-community/whisper-large-v3-mlx",
                 "mlx-community/whisper-medium-mlx", "mlx-community/whisper-small-mlx"):
        if list((hub / ("models--" + repo.replace("/", "--")) / "snapshots").glob("*/weights.*")):
            return repo, True
    return "mlx-community/whisper-large-v3-turbo", False


def clean_env(**extra):
    """The environment for a Python program that isn't Hermes's (mlx_whisper, whisper, ocrmypdf, fileworks): the
    bridge runs inside Hermes's Python, and its PYTHONPATH/PYTHONHOME would make that program load Hermes's numpy
    and Pillow instead of its own (the same as `env -u PYTHONPATH -u PYTHONHOME`)."""
    env = {k: v for k, v in os.environ.items() if k not in ("PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV", "PYTHONSTARTUP")}
    env.update(extra)
    return env


def _engines():
    """Speech engines in order of preference, each (name, runner). All local except the last."""
    out = []
    if sys.platform == "darwin" and tool("mlx_whisper"):
        out.append(("mlx-whisper", _run_mlx))
    if _faster_whisper_python():
        out.append(("faster-whisper", _run_faster))
    if tool("whisper-cli") and os.environ.get("HM_WHISPER_CPP_MODEL"):
        out.append(("whisper.cpp", _run_whisper_cpp))
    if tool("whisper") and os.environ.get("HM_MEDIA_OPENAI_WHISPER", "1") != "0":
        out.append(("openai-whisper", _run_openai_whisper))
    out.append(("hermes-stt", _run_hermes_stt))
    forced = os.environ.get("HM_MEDIA_STT")
    if forced:
        out = [e for e in out if e[0] == forced] or out
    return out


def _stream_percent(proc, job, start, span):
    """Follow a tqdm-style progress bar on stderr (carriage returns, no newlines)."""
    buf = ""
    while True:
        chunk = proc.stderr.read(256)
        if not chunk:
            proc.stderr.close()
            break
        buf = (buf + chunk)[-2000:]
        found = re.findall(r"(\d{1,3})%\|", buf)
        if found:
            job.tick("transcript", start + span * int(found[-1]) / 100.0)


def _run_mlx(job, wav, out_dir, clips=None):
    model, cached = _whisper_model()
    env = clean_env(**({"HF_HUB_OFFLINE": "1"} if cached else {}))
    cmd = [tool("mlx_whisper"), str(wav), "--model", model, "--output-dir", str(out_dir), "--output-name", "raw",
           "--output-format", "json", "--word-timestamps", "True", "--verbose", "False",
           "--condition-on-previous-text", "False"]
    # Not --hallucination-silence-threshold: on a 10 minute recording it took 3:48 instead of 20 s. Silence is
    # handled by clip timestamps and clean_segments' quiet-span check instead.
    if clips:
        cmd += ["--clip-timestamps", clips]
    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, env=env)
    _stream_percent(proc, job, 0.1, 0.85)
    if proc.wait() != 0:
        raise RuntimeError("mlx_whisper exited %d" % proc.returncode)
    return _read_json(Path(out_dir) / "raw.json"), model


_FASTER = r"""
import json, sys
from faster_whisper import WhisperModel
try:
    import torch
    device = "cuda" if torch.cuda.is_available() else "cpu"
except Exception:
    device = "auto"
model = WhisperModel(sys.argv[2], device=device, compute_type="default")
clips = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] else "0"
segments, info = model.transcribe(sys.argv[1], word_timestamps=True, vad_filter=True, condition_on_previous_text=False,
                                  clip_timestamps=clips)
out = {"language": info.language, "segments": []}
total = max(1.0, float(info.duration or 1))
for s in segments:
    out["segments"].append({"start": s.start, "end": s.end, "text": s.text, "avg_logprob": s.avg_logprob,
                            "no_speech_prob": s.no_speech_prob, "compression_ratio": s.compression_ratio,
                            "words": [{"word": w.word, "start": w.start, "end": w.end, "probability": w.probability}
                                      for w in (s.words or [])]})
    sys.stderr.write("%d%%|\r" % int(100 * s.end / total)); sys.stderr.flush()
json.dump(out, open(sys.argv[3], "w"))
"""


def _faster_whisper_python():
    if "_fw" in _TOOLS:
        return _TOOLS["_fw"]
    found = None
    for py in [os.environ.get("HM_FASTER_WHISPER_PYTHON"), sys.executable]:
        if py and Path(py).is_file():
            try:
                if subprocess.run([py, "-c", "import faster_whisper"], capture_output=True, timeout=60,
                                  env=clean_env()).returncode == 0:
                    found = py
                    break
            except Exception:
                pass
    _TOOLS["_fw"] = found
    return found


def _run_faster(job, wav, out_dir, clips=None):
    model = os.environ.get("HM_FASTER_WHISPER_MODEL") or "large-v3-turbo"
    target = Path(out_dir) / "raw.json"
    proc = subprocess.Popen([_faster_whisper_python(), "-c", _FASTER, str(wav), model, str(target), clips or ""],
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, env=clean_env())
    _stream_percent(proc, job, 0.1, 0.85)
    if proc.wait() != 0:
        raise RuntimeError("faster-whisper exited %d" % proc.returncode)
    return _read_json(target), model


def _run_whisper_cpp(job, wav, out_dir, clips=None):
    model = os.environ["HM_WHISPER_CPP_MODEL"]
    base = Path(out_dir) / "raw"
    proc = subprocess.Popen([tool("whisper-cli"), "-m", model, "-f", str(wav), "-ojf", "-of", str(base), "-pp"],
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    _stream_percent(proc, job, 0.1, 0.85)
    if proc.wait() != 0:
        raise RuntimeError("whisper-cli exited %d" % proc.returncode)
    raw = _read_json(str(base) + ".json", {}) or {}
    segments = []
    for item in raw.get("transcription") or []:
        off = item.get("offsets") or {}
        words = [{"word": t.get("text", ""), "start": (t.get("offsets") or {}).get("from", 0) / 1000.0,
                  "end": (t.get("offsets") or {}).get("to", 0) / 1000.0, "probability": t.get("p")}
                 for t in item.get("tokens") or [] if not str(t.get("text", "")).startswith("[_")]
        segments.append({"start": off.get("from", 0) / 1000.0, "end": off.get("to", 0) / 1000.0,
                         "text": item.get("text", ""), "words": words})
    return {"language": (raw.get("result") or {}).get("language"), "segments": segments}, Path(model).name


def _run_openai_whisper(job, wav, out_dir, clips=None):
    model = os.environ.get("HM_OPENAI_WHISPER_MODEL") or "turbo"
    proc = subprocess.Popen([tool("whisper"), str(wav), "--model", model, "--output_dir", str(out_dir),
                             "--output_format", "json", "--word_timestamps", "True", "--verbose", "False",
                             "--condition_on_previous_text", "False"] + (["--clip_timestamps", clips] if clips else []),
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, env=clean_env())
    _stream_percent(proc, job, 0.1, 0.85)
    if proc.wait() != 0:
        raise RuntimeError("whisper exited %d" % proc.returncode)
    return _read_json(Path(out_dir) / (Path(wav).stem + ".json")), model


_HERMES_STT = r"""
import json, os, sys
try:
    from hermes_cli.config import load_env
    for k, v in (load_env() or {}).items():
        os.environ.setdefault(k, v)
except Exception:
    pass
from tools.transcription_tools import transcribe_audio
try:
    r = transcribe_audio(sys.argv[1], source="gateway")
except Exception as e:
    r = {"success": False, "error": type(e).__name__}
print(json.dumps({"ok": bool(r.get("success")), "text": r.get("transcript") or "", "error": r.get("error") or ""}))
"""


def _run_hermes_stt(job, wav, out_dir, clips=None):
    """The profile's own configured speech-to-text (may be a cloud service the user chose). No timestamps."""
    try:
        import hermes_cli
        root = str(Path(hermes_cli.__file__).resolve().parents[1])
    except Exception:
        raise RuntimeError("no local speech engine and Hermes is not importable")
    done = subprocess.run([sys.executable, "-c", _HERMES_STT, str(wav)], capture_output=True, text=True,
                          timeout=1800, cwd=root)
    out = _read_json_text((done.stdout.strip().splitlines() or ["{}"])[-1])
    if not out.get("ok"):
        raise RuntimeError(out.get("error") or "speech-to-text failed")
    seconds = _loudness(wav)[0]
    return {"language": None, "segments": [{"start": 0.0, "end": seconds, "text": out.get("text", ""), "words": []}]}, \
        "configured speech-to-text"


def clean_segments(raw, db=None):
    """Whisper output without its usual noise: silence and music hallucinations, symbol-only lines, loops, and any
    line whose whole span is quiet (db: dB per 100 ms from _loudness)."""
    kept = []
    for seg in (raw or {}).get("segments") or []:
        text = str(seg.get("text") or "").strip()
        if db:
            span = db[int(float(seg.get("start") or 0) * 10):int(float(seg.get("end") or 0) * 10) + 1]
            if span and max(span) <= QUIET_DB:
                continue
        if not text or not re.search(r"\w", text) or set(text) <= set("♪♫ .,!-"):
            continue
        if text.lower() in HALLUCINATIONS and (seg.get("no_speech_prob") or 0) > 0.3:
            continue
        if (seg.get("no_speech_prob") or 0) > 0.6 and (seg.get("avg_logprob") or 0) < -1.0:
            continue
        if (seg.get("compression_ratio") or 0) > 2.6:
            continue
        words = [{"word": str(w.get("word") or "").strip(), "start": round(float(w.get("start") or 0), 3),
                  "end": round(float(w.get("end") or 0), 3)} for w in seg.get("words") or [] if str(w.get("word") or "").strip()]
        kept.append({"start": round(float(seg.get("start") or 0), 3), "end": round(float(seg.get("end") or 0), 3),
                     "text": text, "words": words})
    # Loops: whisper on a tone, hum or music repeats one stock line with full confidence ("Thank you." 223 times
    # over a 2 hour test tone). A stock line 3+ times, or any short line 8+ times in a transcript that is mostly
    # that line, is noise.
    from collections import Counter
    norm = [re.sub(r"[^\w ]", "", s["text"].lower()).strip() for s in kept]
    counts = Counter(norm)
    noisy = {t for t, c in counts.items() if (c >= 3 and (t in {re.sub(r"[^\w ]", "", h) .strip() for h in HALLUCINATIONS}))
             or (c >= 8 and len(t.split()) <= 4 and c >= 0.5 * len(kept))}
    return [s for s, t in zip(kept, norm) if t not in noisy]


def _vtt(segments):
    def ts(s):
        return "%02d:%02d:%06.3f" % (int(s) // 3600, int(s) // 60 % 60, s % 60)
    lines = ["WEBVTT", ""]
    for seg in segments:
        lines += ["%s --> %s" % (ts(seg["start"]), ts(seg["end"])), seg["text"], ""]
    return "\n".join(lines)


def parse_vtt(text):
    """Cues of a WebVTT (or SRT) file as transcript segments. Auto-generated captions repeat the previous line in
    every cue; only the new words are kept."""
    segments, last = [], ""
    stamp = r"(\d+:)?\d{1,2}:\d{2}[.,]\d{3}"
    for block in re.split(r"\n\s*\n", text.replace("\r", "")):
        lines = [l for l in block.strip().splitlines() if l.strip()]
        timing = next((l for l in lines if "-->" in l), None)
        if not timing:
            continue
        found = re.findall(stamp, timing)
        a, b = [m.group(0) for m in re.finditer(stamp, timing)][:2] if len(found) >= 2 else (None, None)
        if a is None:
            continue
        body = [re.sub(r"<[^>]+>", "", l).strip() for l in lines[lines.index(timing) + 1:]]
        body = [l for l in body if l]
        if not body:
            continue
        line = body[-1] if len(body) > 1 and body[0] == last else " ".join(body)
        if line == last:
            continue
        last = line
        segments.append({"start": round(parse_time(a.replace(",", ".")), 3),
                         "end": round(parse_time(b.replace(",", ".")), 3), "text": line, "words": []})
    return segments


def _transcript_step(job, facts):
    captions = job.status.get("captions")
    if captions and Path(captions).is_file():
        segments = parse_vtt(Path(captions).read_text(errors="replace"))
        if segments:
            _write_json(job.dir / "transcript.json", {"engine": "captions", "model": Path(captions).name,
                                                       "language": None, "audio": {"speech": True},
                                                       "segments": segments})
            (job.dir / "transcript.vtt").write_text(_vtt(segments))
            (job.dir / "transcript.txt").write_text("\n".join("[%s] %s" % (clock(x["start"]), x["text"]) for x in segments))
            job.note("transcript from the link's own captions")
            return
    wav = _audio_wav(job, facts)
    try:
        seconds, loud_share, loudest, db = _loudness(wav)
        audio = {"seconds": round(seconds, 2), "loud_share": round(loud_share, 3), "loudest_db": round(loudest, 1)}
        if loudest < -50:
            audio["speech"] = False
            audio["reason"] = "silent"
            _write_json(job.dir / "transcript.json", {"engine": None, "audio": audio, "segments": []})
            job.note("the audio track is silent")
            return "skipped"
        work = job.dir / ".stt"
        work.mkdir(exist_ok=True)
        errors = []
        clips = _clip_arg(speech_regions(db), seconds)
        for name, runner in _engines():
            try:
                raw, model = runner(job, wav, work, clips)
                break
            except Exception as exc:
                errors.append("%s: %s" % (name, str(exc)[:120]))
        else:
            raise RuntimeError("; ".join(errors) or "no speech engine")
        segments = clean_segments(raw, db)
        words = sum(len(s["text"].split()) for s in segments)
        audio["speech"] = words >= 3
        if not audio["speech"]:
            audio["reason"] = "no speech found (music or ambient sound)"
            job.note("no speech found in the audio (music or ambient sound), so there is no transcript")
            segments = []
        result = {"engine": name, "model": model, "language": (raw or {}).get("language"), "audio": audio,
                  "segments": segments}
        if name == "hermes-stt":
            job.note("transcribed by the profile's configured speech-to-text (no local engine), without timestamps")
        _write_json(job.dir / "transcript.json", result)
        (job.dir / "transcript.vtt").write_text(_vtt(segments))
        (job.dir / "transcript.txt").write_text("\n".join("[%s] %s" % (clock(s["start"]), s["text"]) for s in segments))
        shutil.rmtree(work, ignore_errors=True)
    finally:
        wav.unlink(missing_ok=True)


# ---------------------------------------------------------------- key frames

def _analysis_size(facts):
    v = facts["video"]
    w, h = v.get("display_width") or 16, v.get("display_height") or 9
    long_edge = 192
    if w >= h:
        return long_edge, max(8, int(round(long_edge * h / w / 2)) * 2)
    return max(8, int(round(long_edge * w / h / 2)) * 2), long_edge


def keyframe_times(path, timeout=180):
    """Presentation times of the video's keyframes, from packet flags (no decoding: about a second per hour)."""
    try:
        out = _run([tool("ffprobe"), "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time,flags",
                    "-of", "csv=p=0", str(path)], timeout=timeout).stdout
    except Exception:
        return []
    times = []
    for line in out.splitlines():
        pts, _, flags = line.partition(",")
        if "K" in flags:
            try:
                times.append(float(pts))
            except ValueError:
                pass
    return sorted(times)


def _sampling(path, duration):
    """('keyframes', None) when the keyframes alone sample the video densely enough (at least one a second, never
    3 s apart): decoding only them is about 10x faster on 4K HEVC, where the decoder is the bottleneck. Otherwise
    ('fps', rate): every frame is decoded and sampled `rate` times a second, fewer for long videos."""
    keys = keyframe_times(path) if duration >= 60 else []
    if 2 <= len(keys) <= 8000:
        gaps = [b - a for a, b in zip(keys, keys[1:])]
        tail = max(0.0, duration - keys[-1])
        if sum(gaps) / len(gaps) <= 1.0 and max(gaps + [tail]) <= 3.0:
            return "keyframes", None
    rate = 2.0 if duration <= 1200 else max(1 / 30.0, min(2.0, 4000.0 / max(duration, 1)))
    return "fps", float("%.4g" % rate)


def _decode_small(job, facts, mode, rate):
    """The video as tiny grey pictures with their presentation times, in one decode pass: (frames, times).

    fps mode: fps= picks frames by presentation time, so variable frame rate video is sampled by time, not frame
    index. round=up makes sample n the frame on screen AT n/rate (the latest one with pts <= n/rate); the default,
    near, can show a frame from up to half a sample in the future. keyframes mode: only keyframes are decoded and
    each one's time is read from showinfo."""
    import numpy as np
    w, h = _analysis_size(facts)
    size = w * h
    duration = facts.get("duration") or 0
    base = [tool("ffmpeg"), "-nostdin", "-v", "error", "-err_detect", "ignore_err", "-fflags", "+discardcorrupt"]
    if mode == "keyframes":
        base = [tool("ffmpeg"), "-nostdin", "-v", "info", "-hide_banner", "-err_detect", "ignore_err",
                "-skip_frame", "nokey"]
        chain = "scale=%d:%d:flags=area,format=gray,showinfo" % (w, h)
        extra = ["-fps_mode", "passthrough"]
    else:
        chain = "fps=%s:round=up,scale=%d:%d:flags=area,format=gray" % (rate, w, h)
        extra = []
    tail = ["-i", str(job.source), "-map", "0:v:0", "-an", "-sn", "-dn", "-vf", chain, *extra, "-f", "rawvideo", "-"]
    attempts = ([base + ["-hwaccel", "videotoolbox"] + tail] if sys.platform == "darwin" else []) + [base + tail]
    err = ""
    for cmd in attempts:
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        stamps, errors = [], []

        def read_stderr():
            for raw in proc.stderr:
                line = raw.decode(errors="replace")
                m = re.search(r"\bn:\s*\d+.*?\bpts_time:\s*(-?[\d.]+)", line)
                if m:
                    stamps.append(float(m.group(1)))
                elif "Parsed_showinfo" not in line:
                    errors.append(line.strip())

        reader = threading.Thread(target=read_stderr, daemon=True)
        reader.start()
        frames = []
        expected = max(1, duration * (rate or 1.0))
        while True:
            chunk = proc.stdout.read(size)
            if len(chunk) < size:
                break
            frames.append(np.frombuffer(chunk, dtype=np.uint8).reshape(h, w))
            if len(frames) % 20 == 0:
                job.tick("frames", 0.6 * min(1.0, len(frames) / expected))
        proc.stdout.close()
        proc.wait()
        reader.join(timeout=10)
        proc.stderr.close()
        err = errors[-1] if errors else err
        if not frames:
            continue
        if mode == "keyframes":
            if len(stamps) < len(frames):
                continue  # times unknown: try again (or fall back to fps sampling in the caller)
            times = stamps[:len(frames)]
        else:
            times = [k / rate for k in range(len(frames))]
        # Already relative to the start of the file: never shift them so the first decoded frame reads 0:00, or a
        # file whose first seconds are damaged would put every time early.
        return frames, [round(max(0.0, t), 3) for t in times]
    raise RuntimeError("no frames could be decoded (%s)" % err[:160])


def changed(a, b) -> float:
    """Share of pixels whose grey level moved more than codec noise (LUMA_STEP) between two small frames."""
    import numpy as np
    return float((np.abs(a.astype(np.int16) - b.astype(np.int16)) > LUMA_STEP).mean())


def select_keyframes(frames, times, duration, max_frames=MAX_FRAMES):
    """Indexes of the frames worth keeping. Returns (indexes, mode).

    Screen recordings ("screen": most neighbouring samples identical) keep a frame whenever 0.2% of the picture
    changed since the last kept one, so a new URL in the address bar counts but a ticking clock does not. Camera
    footage keeps hard cuts (a spike in change) and drift (12% changed since the last kept frame), at least a few
    seconds apart. A floor in time catches slow changes, and identical pictures are never kept twice."""
    n = len(frames)
    if n == 0:
        return [], "none"
    prev = [0.0] + [changed(frames[i], frames[i - 1]) for i in range(1, n)]
    # "Still" is under 0.3% of the picture changing, so a status-bar clock ticking every sample (most screen
    # recordings have one) doesn't make a screen recording look like camera footage.
    still = sum(1 for d in prev[1:] if d < 0.003) / max(1, n - 1)
    screen = still >= 0.5
    keep_at = 0.002 if screen else 0.12
    min_gap = 0.5 if screen else max(3.0, min(30.0, duration / 120.0))
    floor = max(10.0, min(60.0, duration / 40.0))
    kept, scores = [0], {0: 1.0}
    last, last_t = 0, 0.0
    i = 1
    while i < n:
        t = times[i]
        if t - last_t < min_gap:
            i += 1
            continue
        d = changed(frames[i], frames[last])
        window = sorted(prev[max(1, i - 8):i + 9])
        median = window[len(window) // 2] if window else 0.0
        cut = (not screen) and prev[i] >= 0.3 and prev[i] >= 4 * max(median, 0.01)
        if d >= keep_at or cut or (t - last_t >= floor and d >= 0.0005):
            j = i
            if screen:
                # Let a page finish drawing: take the first sample within 2 s after which nothing moves.
                k = i
                while k + 1 < n and times[k + 1] - times[i] <= 2.0 and prev[k + 1] >= 0.0005:
                    k += 1
                j = k
            kept.append(j)
            scores[j] = d
            last, last_t = j, times[j]
            i = j + 1
            continue
        i += 1
    if len(kept) > max_frames:
        best = sorted(kept[1:], key=lambda k: scores.get(k, 0), reverse=True)[:max_frames - 1]
        kept = [0] + sorted(best)
    return kept, "screen" if screen else "camera"


def _tonemap_chain():
    if "zscale" in _ffmpeg_filters() and "tonemap" in _ffmpeg_filters():
        return ("zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=hable:desat=0,"
                "zscale=t=bt709:m=bt709:r=tv,format=yuv420p,")
    return ""


def extract_frames(source, times, out_dir, facts, edge=FRAME_EDGE, names=None, on_progress=None):
    """Exact frames at `times` (seconds) as JPEGs. Returns [{requested, actual, path}] for those that decoded.
    On a Mac AVFoundation does it (tone maps HDR, primary eye of spatial video); ffmpeg everywhere else."""
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    names = names or ["f%05d.jpg" % k for k in range(len(times))]
    results = []
    h = helper()
    ext = Path(str(source)).suffix.lower()
    if h and ext in (".mov", ".mp4", ".m4v", ".qt", ".3gp") and times:
        with __import__("tempfile").TemporaryDirectory(dir=out_dir) as tmp:
            for start in range(0, len(times), 40):
                batch = times[start:start + 40]
                done = _run([h, "frames", str(source), tmp, str(edge)] + ["%.4f" % t for t in batch], timeout=900)
                got = _read_json_text((done.stdout.strip().splitlines() or ["{}"])[-1])
                for item in got.get("frames") or []:
                    k = start + int(Path(item["path"]).stem[1:])
                    target = out_dir / names[k]
                    os.replace(item["path"], target)
                    results.append({"requested": times[k], "actual": round(float(item["actual"]), 3),
                                    "path": str(target)})
                if on_progress:
                    on_progress(min(len(times), start + 40) / len(times))
        if len(results) >= max(1, len(times) // 2):
            return sorted(results, key=lambda r: r["requested"])
        results = []
    v = (facts or {}).get("video") or {}
    tone = _tonemap_chain() if v.get("hdr") else ""
    w, hgt = v.get("display_width") or 0, v.get("display_height") or 0
    scale = ("scale=%d:-2" % min(edge, w)) if w >= hgt else ("scale=-2:%d" % min(edge, hgt))
    from concurrent.futures import ThreadPoolExecutor

    def one(k):
        target = out_dir / names[k]
        cmd = [tool("ffmpeg"), "-nostdin", "-v", "error", "-y", "-ss", "%.4f" % times[k], "-i", str(source),
               "-frames:v", "1", "-vf", tone + scale + ",showinfo", "-q:v", "3", str(target)]
        done = _run(cmd, timeout=180)
        if target.is_file() and target.stat().st_size > 0:
            m = re.search(r"pts_time:\s*(-?[\d.]+)", done.stderr or "")
            # -ss before -i resets timestamps to the seek point, so showinfo's pts is the offset past it.
            actual = times[k] + float(m.group(1)) if m else times[k]
            return {"requested": times[k], "actual": round(actual, 3), "path": str(target)}
        return None

    with ThreadPoolExecutor(max_workers=4) as pool:
        for n, item in enumerate(pool.map(one, range(len(times))), 1):
            if item:
                results.append(item)
            if on_progress and n % 4 == 0:
                on_progress(n / len(times))
    return sorted(results, key=lambda r: r["requested"])


def _frames_step(job, facts):
    duration = facts.get("duration") or 0
    mode, rate = _sampling(job.source, duration)
    try:
        small, stamps = _decode_small(job, facts, mode, rate)
    except RuntimeError:
        if mode != "keyframes":
            raise
        mode, rate = "fps", 2.0 if duration <= 1200 else max(1 / 30.0, min(2.0, 4000.0 / max(duration, 1)))
        small, stamps = _decode_small(job, facts, mode, rate)
    decodable = stamps[-1] + (1 / rate if rate else 0.5) if stamps else 0.0
    if duration and decodable < duration * 0.9 - 2:
        job.note("only the first %s of %s could be decoded (the file looks cut off or damaged)"
                 % (clock(decodable), clock(duration)))
    picked, kind = select_keyframes(small, stamps, decodable or duration)
    times = [stamps[i] for i in picked]
    frames_dir = job.dir / "frames"
    shutil.rmtree(frames_dir, ignore_errors=True)
    # The time is in each frame's name (frame 6 at 4:18 is f00006-0258.00s.jpg); nothing is drawn with ffmpeg's
    # drawtext, which Homebrew's ffmpeg doesn't have. Contact sheets label their cells with Pillow.
    names = ["f%05d-%07.2fs.jpg" % (k + 1, t) for k, t in enumerate(times)]
    frames = extract_frames(job.source, times, frames_dir, facts, names=names,
                            on_progress=lambda f: job.tick("frames", 0.6 + 0.4 * f))
    unique, seen = [], set()
    for item in frames:
        if item["actual"] in seen:
            Path(item["path"]).unlink(missing_ok=True)
            continue
        seen.add(item["actual"])
        unique.append(item)
    frames = unique
    if not frames:
        raise RuntimeError("key frames could not be extracted")
    v = facts.get("video") or {}
    if v.get("hdr") and not (helper() or _tonemap_chain()):
        job.note("HDR frames are not tone mapped (this ffmpeg has no zscale), so they look flat and dim")
    elif v.get("hdr"):
        job.note("HDR frames tone mapped to SDR")
    for item in frames:
        item["path"] = str(Path(item["path"]).relative_to(job.dir))
    _write_json(job.dir / "scenes.json", {"mode": kind, "sampling": mode, "sample_rate": rate, "samples": len(small),
                                         "decodable_seconds": round(decodable, 2), "frames": frames})
    job.note("%d key frames (%s)" % (len(frames), "screen recording: new frame whenever the screen changes"
                                     if kind == "screen" else "camera: cuts and big changes"))


# ---------------------------------------------------------------- screen text

def clean_ocr(lines):
    """OCR lines worth reading: at least two letters or digits (video-context's rule), trimmed, no repeats."""
    out, seen = [], set()
    for line in lines:
        text = " ".join(str(line).split())
        if len(re.findall(r"[^\W_]", text)) < 2 or text in seen:
            continue
        seen.add(text)
        out.append(text)
    return out


def ocr_images(paths):
    """{path: [lines]} for images, by Apple Vision when available, else tesseract, else empty."""
    result = {}
    h = helper()
    if h:
        for start in range(0, len(paths), 50):
            batch = [str(p) for p in paths[start:start + 50]]
            done = _run([h, "ocr"] + batch, timeout=900)
            for line in done.stdout.splitlines():
                item = _read_json_text(line)
                if item.get("path"):
                    result[item["path"]] = clean_ocr(x.get("text", "") for x in item.get("lines") or []
                                                     if (x.get("confidence") or 0) >= 0.3)
        if result:
            return result, "apple-vision"
    tess = tool("tesseract")
    if tess:
        from concurrent.futures import ThreadPoolExecutor

        def one(p):
            done = _run([tess, str(p), "stdout", "--psm", "3"], timeout=120)
            return str(p), clean_ocr(done.stdout.splitlines())

        with ThreadPoolExecutor(max_workers=4) as pool:
            result = dict(pool.map(one, paths))
        return result, "tesseract"
    return {str(p): [] for p in paths}, None


def _ocr_step(job, facts):
    scenes = _read_json(job.dir / "scenes.json", {}) or {}
    frames = scenes.get("frames") or []
    paths = [job.dir / f["path"] for f in frames]
    texts, engine = ocr_images(paths)
    if engine is None:
        job.note("no OCR engine on this computer (Apple Vision or tesseract), so screen text is missing")
        return "skipped"
    entries = [{"t": f["actual"], "frame": f["path"], "lines": texts.get(str(job.dir / f["path"]), [])} for f in frames]
    _write_json(job.dir / "ocr.json", {"engine": engine, "frames": entries})


# ---------------------------------------------------------------- contact sheets

def _font(size, bold=False):
    from PIL import ImageFont
    for name in ("/System/Library/Fonts/SFNSMono.ttf", "/System/Library/Fonts/Menlo.ttc",
                 "C:/Windows/Fonts/consola.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"):
        try:
            return ImageFont.truetype(name, size)
        except OSError:
            continue
    try:
        return ImageFont.load_default(size)
    except TypeError:
        return ImageFont.load_default()


def compose_sheet(items, target, title, cell=SHEET_CELL, columns=3):
    """A grid of frames, each with '#n m:ss' burned into its corner (the frame's decoded time), and a header line.
    items: [{"path", "t", "n"}]. Returns the sheet's pixel size."""
    from PIL import Image, ImageDraw
    if not items:
        return None
    with Image.open(items[0]["path"]) as first:
        aspect = first.width / max(1, first.height)
    cw = cell if aspect >= 1 else int(cell * 0.62)
    ch = max(16, int(round(cw / aspect)))
    caption = max(22, cw // 18)
    rows = math.ceil(len(items) / columns)
    header = 34
    sheet = Image.new("RGB", (cw * columns, header + (ch + caption) * rows), (16, 16, 18))
    draw = ImageDraw.Draw(sheet)
    draw.text((10, 7), title[:120], fill=(235, 235, 235), font=_font(18))
    badge_font = _font(max(14, caption - 6))
    for k, item in enumerate(items):
        # The time goes in a strip under the picture, never over it: the top-left corner of a screen recording is
        # where the URL is.
        x, y = (k % columns) * cw, header + (k // columns) * (ch + caption)
        try:
            with Image.open(item["path"]) as im:
                im = im.convert("RGB")
                im.thumbnail((cw, ch))
                sheet.paste(im, (x + (cw - im.width) // 2, y + (ch - im.height) // 2))
        except OSError:
            continue
        draw.text((x + 8, y + ch + 3), "#%d  %s" % (item["n"], clock(item["t"])), fill=(255, 255, 255), font=badge_font)
        draw.rectangle([x, y, x + cw - 1, y + ch + caption - 1], outline=(48, 48, 52))
    sheet.save(target, "JPEG", quality=85)
    return sheet.size


def _sheets_step(job, facts):
    scenes = _read_json(job.dir / "scenes.json", {}) or {}
    frames = scenes.get("frames") or []
    items = [{"path": str(job.dir / f["path"]), "t": f["actual"], "n": k + 1} for k, f in enumerate(frames)]
    out = {"sheets": [], "overview": []}
    for folder in ("sheets", "overview"):
        shutil.rmtree(job.dir / folder, ignore_errors=True)
        (job.dir / folder).mkdir()
    chunks = [items[k:k + 9] for k in range(0, len(items), 9)]
    for k, chunk in enumerate(chunks, 1):
        rel = "sheets/sheet-%03d.jpg" % k
        title = "%s  |  sheet %d of %d  |  %s to %s" % (job.name, k, len(chunks), clock(chunk[0]["t"]), clock(chunk[-1]["t"]))
        size = compose_sheet(chunk, job.dir / rel, title)
        out["sheets"].append({"path": rel, "first": chunk[0]["n"], "last": chunk[-1]["n"], "start": chunk[0]["t"],
                              "end": chunk[-1]["t"], "size": size})
        job.tick("sheets", k / (len(chunks) + 1))
    if len(items) > OVERVIEW_CELLS:
        step = len(items) / OVERVIEW_CELLS
        picks = [items[int(k * step)] for k in range(OVERVIEW_CELLS)]
        groups = [picks[k:k + 9] for k in range(0, len(picks), 9)]
        for k, group in enumerate(groups, 1):
            rel = "overview/overview-%d.jpg" % k
            title = "%s  |  overview %d of %d  |  %s to %s" % (job.name, k, len(groups), clock(group[0]["t"]),
                                                              clock(group[-1]["t"]))
            size = compose_sheet(group, job.dir / rel, title)
            out["overview"].append({"path": rel, "frames": [g["n"] for g in group], "start": group[0]["t"],
                                    "end": group[-1]["t"], "size": size})
    else:
        out["overview"] = list(out["sheets"])
    _write_json(job.dir / "sheets.json", out)


# ---------------------------------------------------------------- watch copy

def _listen_step(job, facts):
    """Audio a video model can hear through video_analyze, which only takes video containers: the original audio
    (stereo, 96 kb/s AAC) under a still frame at 1 fps, in parts within the tool's size cap. Gemini hears it as it
    would the file itself."""
    duration = facts.get("duration") or 0
    if not duration or duration > 6 * 3600:
        return "skipped"
    bps = 96000 + 8000
    span = min(duration, WATCH_PART_BYTES * 8 * 0.9 / bps)
    parts = max(1, math.ceil(duration / span))
    span = duration / parts
    folder = job.dir / "watch"
    shutil.rmtree(folder, ignore_errors=True)
    folder.mkdir()
    out = []
    for k in range(parts):
        target = folder / ("listen-%02d.mp4" % (k + 1))
        cmd = [tool("ffmpeg"), "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=320x180:r=1",
               "-ss", "%.3f" % (k * span), "-t", "%.3f" % span, "-i", str(job.source), "-map", "0:v", "-map", "1:a:0",
               "-shortest", "-c:v", "libx264" if sys.platform != "darwin" else "h264_videotoolbox", "-b:v", "8k",
               "-c:a", "aac", "-b:a", "96k", "-ar", "48000", "-movflags", "+faststart", str(target)]
        # 48 kHz: ffmpeg's AAC encoder spun forever on 22 kHz mono voice memos at 96 kb/s. The timeout scales with
        # the part's length, so a stuck encoder fails the step in minutes, never the 30 the old cap allowed.
        _run(cmd, timeout=int(120 + span * 2))
        if not target.is_file() or target.stat().st_size == 0:
            raise RuntimeError("the listening copy could not be made")
        out.append({"path": str(target.relative_to(job.dir)), "start": round(k * span, 3),
                    "end": round((k + 1) * span, 3), "bytes": target.stat().st_size})
        job.tick("watch", (k + 1) / parts)
    _write_json(job.dir / "watch.json", {"parts": out, "audio_only": True})


def _watch_step(job, facts):
    """A copy small enough for a video model's tool (Hermes video_analyze takes 50 MB of base64): 720p, 2 fps,
    mono audio, in parts of at most 15 minutes. Times inside a part start at that part's start."""
    duration = facts.get("duration") or 0
    if not duration or duration > 4 * 3600:
        job.note("no small video copy (the video is longer than 4 hours)" if duration else "no small video copy")
        return "skipped"
    v = facts.get("video") or {}
    parts = max(1, math.ceil(duration / WATCH_PART_SECONDS))
    span = duration / parts
    folder = job.dir / "watch"
    shutil.rmtree(folder, ignore_errors=True)
    folder.mkdir()
    landscape = (v.get("display_width") or 1) >= (v.get("display_height") or 1)
    scale = "scale='min(1280,iw)':-2" if landscape else "scale=-2:'min(1280,ih)'"
    has_audio = bool(facts.get("audio"))
    out = []
    for k in range(parts):
        start = k * span
        target = folder / ("part-%02d.mp4" % (k + 1))
        budget_bits = WATCH_PART_BYTES * 8 * 0.92
        audio_bps = 32000 if has_audio else 0
        video_bps = int(max(60000, min(600000, budget_bits / max(span, 1) - audio_bps)))
        for attempt in range(3):
            enc = (["-c:v", "h264_videotoolbox", "-b:v", str(video_bps), "-maxrate", str(int(video_bps * 1.3)),
                    "-allow_sw", "1"] if sys.platform == "darwin" else
                   ["-c:v", "libx264", "-preset", "veryfast", "-b:v", str(video_bps), "-maxrate",
                    str(int(video_bps * 1.3)), "-bufsize", str(video_bps * 2)])
            cmd = [tool("ffmpeg"), "-nostdin", "-v", "error", "-y", "-ss", "%.3f" % start, "-t", "%.3f" % span,
                   "-err_detect", "ignore_err", "-i", str(job.source), "-map", "0:v:0"]
            cmd += (["-map", "0:a:0", "-c:a", "aac", "-b:a", "32k", "-ac", "1", "-ar", "48000"] if has_audio else ["-an"])
            cmd += ["-vf", _tonemap_chain() * bool(v.get("hdr")) + "fps=2," + scale, *enc, "-pix_fmt", "yuv420p",
                    "-movflags", "+faststart", "-progress", "pipe:1", str(target)]
            proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
            with proc.stdout:
                for line in proc.stdout:
                    if line.startswith("out_time_us="):
                        try:
                            job.tick("watch", (k + int(line.split("=", 1)[1]) / 1e6 / span) / parts)
                        except ValueError:
                            pass
            proc.wait()
            if target.is_file() and 0 < target.stat().st_size <= WATCH_PART_BYTES:
                break
            video_bps = int(video_bps * 0.55)
        if not target.is_file() or target.stat().st_size == 0:
            raise RuntimeError("the small copy could not be encoded")
        out.append({"path": str(target.relative_to(job.dir)), "start": round(start, 3), "end": round(start + span, 3),
                    "bytes": target.stat().st_size})
    _write_json(job.dir / "watch.json", {"parts": out, "fps": 2, "max_edge": 1280})


# ---------------------------------------------------------------- every other file (fileworks)

def _build_file(job: Job):
    """Documents, archives, 3D, bio and chemistry, data and images: the fileworks worker reads the file (in its own
    Python), this side reads the pictures it marks (scanned pages, photos) and writes digest.md."""
    if job.source.stat().st_size == 0:
        for s in STEPS_FILE:
            job.status["steps"][s] = "skipped"
        job.save(state="failed", error="The file is empty (0 bytes).", finished=time.time())
        (job.dir / "digest.md").write_text("# %s\n\nThe file is empty (0 bytes).\n" % job.name)
        return
    job.step("extract", "running")
    for old in ("previews", "inner", "contents", "attachments"):
        shutil.rmtree(job.dir / old, ignore_errors=True)
    py = fileworks()
    cmd = ([py, "-E"] if not py.endswith((".cmd", "fileworks-python")) else [py]) + [
        str(WORKER), str(job.source), str(job.dir), "--kind", job.kind, "--pages", "10"]
    # Never hand the worker the bridge's Python settings: Hermes's packages would shadow fileworks' own.
    env = clean_env(PYTHONWARNINGS="ignore")
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
                            encoding="utf-8", errors="replace")
    errors = []
    reader = threading.Thread(target=lambda: errors.extend(proc.stderr.read().splitlines()[-5:]), daemon=True)
    reader.start()
    deadline = time.monotonic() + float(os.environ.get("HM_FILEWORKS_TIMEOUT") or 900)
    with proc.stdout:
        for line in proc.stdout:
            item = _read_json_text(line)
            if "progress" in item:
                job.tick("extract", float(item["progress"]))
            if time.monotonic() > deadline:
                proc.kill()
                break
    proc.wait()
    reader.join(timeout=5)
    proc.stderr.close()
    facts = _read_json(job.dir / "facts.json")
    if not facts:
        job.step("extract", "failed")
        job.status["steps"].update(ocr="skipped", digest="skipped")
        job.save(state="failed", retry=True, finished=time.time(),
                 error="The file could not be read (%s)." % ((errors or ["the reader stopped"])[-1][:200]))
        return
    for problem in facts.get("problems") or []:
        job.note(problem)
    job.step("extract", "done")
    marked = facts.get("needs_ocr") or []
    if marked:
        job.step("ocr", "running")
        texts, engine = ocr_images([job.dir / m["path"] for m in marked])
        found = [{"label": m["label"], "path": m["path"], "lines": texts.get(str(job.dir / m["path"]), [])} for m in marked]
        _write_json(job.dir / "ocr.json", {"engine": engine, "images": found})
        job.step("ocr", "done" if engine else "skipped")
        if not engine:
            job.note("no OCR engine on this computer, so text in pictures is missing")
    else:
        job.step("ocr", "skipped")
    job.step("digest", "running")
    _write_file_markdown(job, facts)
    job.step("digest", "done")
    job.save(state="done", finished=time.time(), failed_steps=[s for s, v in job.status["steps"].items() if v == "failed"],
             summary=facts.get("summary"))


def _write_file_markdown(job, facts):
    lines = ["# %s" % job.name, "", facts.get("summary") or "", ""]
    if facts.get("problems"):
        lines += ["Not everything could be read: " + "; ".join(facts["problems"]), ""]
    previews = facts.get("previews") or []
    if previews:
        lines += ["Pictures in previews/: " + ", ".join("%s (%s)" % (Path(p["path"]).name, p["label"]) for p in previews), ""]
    body = (job.dir / "extract.md").read_text() if (job.dir / "extract.md").is_file() else ""
    lines.append(body.strip())
    ocr = _read_json(job.dir / "ocr.json", {}) or {}
    shown = [i for i in ocr.get("images") or [] if i.get("lines")]
    if shown:
        lines += ["", "## Text read from the pictures (OCR, %s)" % ocr.get("engine"), ""]
        for item in shown:
            lines += ["### %s" % item["label"], "", "\n".join(item["lines"]), ""]
    (job.dir / "digest.md").write_text("\n".join(lines).strip() + "\n")


def file_facts(directory):
    return _read_json(Path(directory) / "facts.json", {}) or {}


# ---------------------------------------------------------------- reading a digest back

def load(directory) -> dict:
    d = Path(directory)
    return {"dir": d, "status": status(d), "probe": _read_json(d / "probe.json", {}) or {},
            "transcript": _read_json(d / "transcript.json", {}) or {}, "scenes": _read_json(d / "scenes.json", {}) or {},
            "ocr": _read_json(d / "ocr.json", {}) or {}, "sheets": _read_json(d / "sheets.json", {}) or {},
            "watch": _read_json(d / "watch.json", {}) or {}, "captions": _read_json(d / "captions.json", {}) or {}}


def facts_line(data) -> str:
    p, s = data["probe"], data["status"]
    bits = []
    if p.get("duration"):
        bits.append(clock(p["duration"]) + " long")
    v = p.get("video") or {}
    if v:
        bits.append("%sx%s" % (v.get("display_width"), v.get("display_height")))
        if v.get("fps"):
            bits.append("%s fps%s" % (("%.2f" % v["fps"]).rstrip("0").rstrip("."),
                                       " (variable)" if v.get("variable_frame_rate") else ""))
        bits.append(str(v.get("codec")))
    if p.get("audio"):
        bits.append("audio: " + ", ".join(str(a.get("codec")) for a in p["audio"]))
    elif p.get("kind"):
        bits.append("no audio track")
    if p.get("size"):
        bits.append("%.1f MB" % (p["size"] / 1e6))
    line = ", ".join(bits)
    notes = [n for n in s.get("notes") or [] if not n.endswith("failed")]
    return line + (". " + "; ".join(notes) + "." if notes else "")


def timeline(data, start=None, end=None, max_line=320):
    """Screen text and speech merged in time order: [(seconds, kind, text)]. Screen entries list only the lines
    that were not on the previous key frame, so a long static page is described once."""
    events = []
    previous = set()
    sheets = {}
    for sheet in data["sheets"].get("sheets") or []:
        for n in range(sheet["first"], sheet["last"] + 1):
            sheets[n] = (Path(sheet["path"]).name, n - sheet["first"] + 1)
    ocr = {e["frame"]: e["lines"] for e in data["ocr"].get("frames") or []}
    for n, frame in enumerate(data["scenes"].get("frames") or [], 1):
        lines = ocr.get(frame["path"])
        where = "frame %d%s" % (n, " (%s cell %d)" % sheets[n] if n in sheets else "")
        if lines is None:
            text = "%s: %s" % (where, frame["path"])
        else:
            new = [l for l in lines if l not in previous]
            previous = set(lines)
            shown = " | ".join(new) if new else "(same text as before)" if lines else "(no text on screen)"
            if len(shown) > max_line:
                shown = shown[:max_line - 1] + "…"
            text = "%s: %s" % (where, shown)
        events.append((frame["actual"], "screen", text))
    frames = data["scenes"].get("frames") or []
    for number, caption in (data.get("captions") or {}).items():
        try:
            events.append((frames[int(number) - 1]["actual"], "scene", "frame %s: %s" % (number, caption)))
        except (ValueError, IndexError, KeyError):
            continue
    for seg in data["transcript"].get("segments") or []:
        events.append((seg["start"], "said", seg["text"]))
    events.sort(key=lambda e: (e[0], {"screen": 0, "scene": 1}.get(e[1], 2)))
    if start is not None or end is not None:
        lo, hi = start if start is not None else -1, end if end is not None else float("inf")
        events = [e for e in events if lo <= e[0] <= hi]
    return events


def _write_markdown(job, facts):
    data = load(job.dir)
    data["status"] = job.status
    lines = ["# %s" % job.name, ""]
    if facts.get("error"):
        lines += ["This %s could not be read: %s" % (job.kind, facts["error"]), ""]
        (job.dir / "digest.md").write_text("\n".join(lines))
        return
    lines += ["%s %s" % (job.kind.capitalize(), facts_line(data).rstrip(".") + "."), ""]
    t = data["transcript"]
    audio = t.get("audio") or {}
    if t.get("segments"):
        lines.append("Speech: transcribed locally by %s (%s), language %s." % (t.get("engine"), t.get("model"),
                                                                              t.get("language") or "unknown"))
    elif audio.get("reason"):
        lines.append("Speech: none (%s)." % audio["reason"])
    if data["ocr"].get("engine"):
        lines.append("Screen text: read from %d key frames by %s." % (len(data["ocr"].get("frames") or []),
                                                                       data["ocr"]["engine"]))
    lines += ["", "Files in this folder: digest.md (this page), probe.json, transcript.txt/.vtt/.json, scenes.json, "
              "frames/ (key frames), ocr.json, sheets/ (3x3 contact sheets, time burned in), overview/, watch/ "
              "(small copy for video tools).", "", "## Timeline", ""]
    for at, kind, text in timeline(data):
        lines.append("[%s] %s %s" % (clock(at), {"screen": "screen", "scene": "scene:"}.get(kind, "said:"), text))
    (job.dir / "digest.md").write_text("\n".join(lines) + "\n")


# ---------------------------------------------------------------- exports into a profile

EXPORT_DIR = ("attachments", "mobile", "digests")


def export(directory, home):
    """Mirror the digest into <profile>/attachments/mobile/digests/<sha>, which every Hermes terminal backend can
    read. Hard links, so it costs no space; kept in step as the build goes on. Returns the mirror's path."""
    directory = Path(directory)
    target = Path(home).resolve().joinpath(*EXPORT_DIR) / directory.name
    target.mkdir(mode=0o700, parents=True, exist_ok=True)
    with _GUARD:
        s = status(directory)
        exports = s.get("exports") or []
        if str(target) not in exports:
            s["exports"] = exports + [str(target)]
            _write_json(directory / "status.json", s)
    _mirror(directory, target)
    return target


def _sync_exports(job):
    for target in job.status.get("exports") or []:
        try:
            _mirror(job.dir, Path(target))
        except OSError:
            pass


def _mirror(src: Path, dst: Path):
    if src.resolve() == dst.resolve():
        return
    for path in src.rglob("*"):
        rel = path.relative_to(src)
        if any(part.startswith(".") for part in rel.parts) or path.name.endswith(".tmp"):
            continue
        out = dst / rel
        if path.is_dir():
            out.mkdir(mode=0o700, parents=True, exist_ok=True)
            continue
        try:
            if out.exists():
                a, b = path.stat(), out.stat()
                if (a.st_ino == b.st_ino and a.st_dev == b.st_dev) or (path.name != "status.json" and
                                                                       a.st_size == b.st_size and a.st_mtime <= b.st_mtime):
                    continue
                out.unlink()
            out.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            if path.name == "status.json":
                shutil.copyfile(path, out)
            else:
                try:
                    os.link(path, out)
                except OSError:
                    shutil.copyfile(path, out)
        except OSError:
            continue


def prune(days=None):
    """Digests unused for HERMES_MOBILE_DIGEST_DAYS days (default: kept forever), with their mirrors."""
    try:
        days = float(days if days is not None else os.environ.get("HERMES_MOBILE_DIGEST_DAYS") or 0)
    except ValueError:
        days = 0
    if days <= 0:
        return 0
    cutoff, removed = time.time() - days * 86400, 0
    for d in cache_root().iterdir():
        if not re.fullmatch(r"[0-9a-f]{64}", d.name):
            continue
        s = status(d)
        if (s.get("used") or s.get("updated") or 0) < cutoff and d.name not in _JOBS:
            for mirror in s.get("exports") or []:
                shutil.rmtree(mirror, ignore_errors=True)
            shutil.rmtree(d, ignore_errors=True)
            removed += 1
    return removed
