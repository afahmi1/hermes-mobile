#!/usr/bin/env python3
"""Drill down into a media digest (bridge_digest.py) from any agent's terminal, whatever model it runs.

    hm_media.py status     <digest dir>                 what is ready, what is still being prepared
    hm_media.py wait       <digest dir> [--timeout S]   wait until the digest is finished (default 600 s)
    hm_media.py at         <digest dir> <time>          the exact frame at a time: image path, screen text, speech
    hm_media.py frames     <digest dir> <from> <to> [--count N]   a contact sheet of that window, with screen text
    hm_media.py search     <digest dir> <words...>      when the words are said or shown (--all: every digest)
    hm_media.py transcript <digest dir> [<from> <to>]   the transcript with times
    hm_media.py text       <digest dir> [<from> <to>]   the merged timeline of screen text and speech
    hm_media.py digest     <file> [--wait S]            build (or reuse) a digest for any local video or audio file
    hm_media.py fetch      <url> [--wait S]             download a video link (YouTube, X, TikTok...) with yt-dlp,
                                                        its captions first, and digest it

Times look like 4:20, 1:02:03, 260 or 4m20s. Images are written inside the digest folder (screens/) so they can
be looked at with vision_analyze or attached to a reply.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import unicodedata
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bridge_digest as bd  # noqa: E402


def _dir(path):
    d = Path(path).expanduser()
    if not (d / "status.json").is_file():
        sys.exit("Not a media digest folder (no status.json): %s" % d)
    return d


def _speech_near(data, t, before=15.0, after=15.0):
    return [s for s in data["transcript"].get("segments") or [] if s["end"] >= t - before and s["start"] <= t + after]


def _frame_on_screen(data, t):
    """The key frame showing at time t: the last one at or before it."""
    frames = data["scenes"].get("frames") or []
    best = None
    for n, f in enumerate(frames, 1):
        if f["actual"] <= t + 0.01:
            best = (n, f)
    return best


def cmd_status(a):
    s = bd.status(_dir(a.dir))
    print(s.get("label") or s.get("state"))
    for step, state in (s.get("steps") or {}).items():
        print("  %-11s %s" % (step, state))
    for note in s.get("notes") or []:
        print("  note: %s" % note)
    if s.get("error"):
        print("  error: %s" % s["error"])


def cmd_wait(a):
    d = _dir(a.dir)
    s = bd.wait(d, a.timeout, on_progress=lambda label: print(label, flush=True))
    if s.get("state") not in ("done", "failed"):
        sys.exit("Still preparing after %d s: %s" % (a.timeout, s.get("label")))
    print("Ready: %s" % (d / "digest.md"))


def _extract(d, data, times, folder, names):
    source = bd.source_of(d)
    if source is None:
        return None
    return bd.extract_frames(source, times, d / folder, data["probe"], names=names)


def cmd_at(a):
    d = _dir(a.dir)
    data = bd.load(d)
    t = bd.parse_time(a.time)
    duration = data["probe"].get("duration") or 0
    if duration and t > duration:
        sys.exit("%s is past the end of the video (%s)." % (bd.clock(t), bd.clock(duration)))
    name = "at-%09.3f.jpg" % t
    target = d / "screens" / name
    actual, image = t, None
    if target.is_file():
        image = target
    elif (data["probe"].get("video") or {}):
        got = _extract(d, data, [t], "screens", [name])
        if got:
            image, actual = Path(got[0]["path"]), got[0]["actual"]
    on_screen = _frame_on_screen(data, t)
    if image is None and on_screen:
        image = d / on_screen[1]["path"]
        actual = on_screen[1]["actual"]
        print("(The original file is gone; showing the key frame on screen at that time.)")
    if image is not None:
        print("Frame at %s: %s" % (bd.clock(actual), image))
        lines = bd.ocr_images([image])[0].get(str(image)) or []
        print("Screen text:" + ("\n  " + "\n  ".join(lines) if lines else " (none found)"))
        print("Look at it with vision_analyze on that path for anything text can't tell you.")
    if on_screen:
        n, f = on_screen
        print("Key frame %d (since %s) is the last screen change before it." % (n, bd.clock(f["actual"])))
    near = _speech_near(data, t)
    print("Said around %s:" % bd.clock(t) + ("\n" + "\n".join("  [%s] %s" % (bd.clock(s["start"]), s["text"])
                                                               for s in near) if near else " (nothing)"))


def cmd_frames(a):
    d = _dir(a.dir)
    data = bd.load(d)
    t1, t2 = bd.parse_time(a.start), bd.parse_time(a.end)
    if t2 <= t1:
        sys.exit("The window must end after it starts.")
    count = max(1, min(36, a.count))
    times = [t1 + (t2 - t1) * k / max(1, count - 1) for k in range(count)] if count > 1 else [t1]
    folder = "screens/win-%09.3f-%09.3f-%d" % (t1, t2, count)
    names = ["w%02d.jpg" % k for k in range(count)]
    got = _extract(d, data, times, folder, names)
    if not got:
        keys = [f for f in data["scenes"].get("frames") or [] if t1 <= f["actual"] <= t2]
        if not keys:
            sys.exit("The original file is gone and no key frame falls in that window.")
        print("(The original file is gone; using the key frames in that window.)")
        got = [{"actual": f["actual"], "path": str(d / f["path"])} for f in keys]
    items = [{"path": g["path"], "t": g["actual"], "n": k + 1} for k, g in enumerate(got)]
    sheet = d / (folder + ".jpg")
    sheet.parent.mkdir(parents=True, exist_ok=True)
    bd.compose_sheet(items, sheet, "%s to %s (%d frames)" % (bd.clock(t1), bd.clock(t2), len(items)))
    print("Contact sheet %s to %s: %s" % (bd.clock(t1), bd.clock(t2), sheet))
    texts = bd.ocr_images([Path(g["path"]) for g in got])[0]
    previous = set()
    for item in items:
        lines = texts.get(str(item["path"])) or []
        new = [l for l in lines if l not in previous]
        previous = set(lines)
        print("  #%d %s %s" % (item["n"], bd.clock(item["t"]), " | ".join(new) if new else "(same text)"))
    print("Each frame is also saved on its own in %s." % (d / folder))


def _fold(text):
    text = unicodedata.normalize("NFKD", str(text)).encode("ascii", "ignore").decode().casefold()
    return re.sub(r"[^\w\s./:?=&-]", " ", text)


def _score(query, text):
    """1.0 for the exact phrase, 0.8 when every word is there (agentic-video's scoring), else 0."""
    q, t = _fold(query).strip(), _fold(text)
    if not q:
        return 0.0
    if q in t:
        return 1.0
    words = [w for w in q.split() if len(w) > 1]
    return 0.8 if words and all(re.search(r"\b%s" % re.escape(w), t) for w in words) else 0.0


def search(d, query):
    data = bd.load(d)
    hits = []
    segments = data["transcript"].get("segments") or []
    for k, seg in enumerate(segments):
        score = _score(query, seg["text"])
        if not score:
            # A phrase split across lines: try it with its neighbours (video-context's +-1 window).
            joined = " ".join(s["text"] for s in segments[max(0, k - 1):k + 2])
            score = 0.6 * bool(_score(query, joined) == 1.0)
        if score:
            words = [w for w in seg.get("words") or [] if _fold(w["word"]).strip(" .,!?") in _fold(query).split()]
            at = words[0]["start"] if words else seg["start"]
            hits.append((score, at, "said", seg["text"]))
    previous = set()
    for n, entry in enumerate(data["ocr"].get("frames") or [], 1):
        lines = entry.get("lines") or []
        for line in lines:
            score = _score(query, line)
            if score and line not in previous:
                hits.append((score * 0.95, entry["t"], "screen (frame %d)" % n, line))
        previous = set(lines)
    seen, out = set(), []
    for score, at, kind, text in sorted(hits, key=lambda h: (-h[0], h[1])):
        key = (round(at), kind, text)
        if key not in seen:
            seen.add(key)
            out.append((score, at, kind, text))
    return sorted(out[:50], key=lambda h: h[1])


def cmd_search(a):
    query = " ".join(a.words)
    if a.all:
        roots = sorted(bd.cache_root().iterdir())
        found = 0
        for d in roots:
            if not (d / "status.json").is_file():
                continue
            hits = search(d, query)
            if hits:
                found += 1
                names = bd.status(d).get("names") or [d.name[:12]]
                print("%s  (%s)" % (names[0], d))
                for score, at, kind, text in hits[:10]:
                    print("  [%s] %s: %s" % (bd.clock(at), kind, text))
        if not found:
            print("No digest mentions %r." % query)
        return
    hits = search(_dir(a.dir), query)
    if not hits:
        print("Not found in the transcript or the screen text: %r" % query)
        return
    for score, at, kind, text in hits:
        print("[%s] %s: %s" % (bd.clock(at), kind, text))


def _window(a):
    lo = bd.parse_time(a.start) if a.start else None
    hi = bd.parse_time(a.end) if a.end else None
    return lo, hi


def cmd_transcript(a):
    d = _dir(a.dir)
    data = bd.load(d)
    lo, hi = _window(a)
    segments = data["transcript"].get("segments") or []
    if not segments:
        print("No transcript: %s" % ((data["transcript"].get("audio") or {}).get("reason") or
                                     bd.status(d).get("label") or "nothing was said"))
        return
    for s in segments:
        if (lo is None or s["end"] >= lo) and (hi is None or s["start"] <= hi):
            print("[%s] %s" % (bd.clock(s["start"]), s["text"]))


def cmd_text(a):
    d = _dir(a.dir)
    lo, hi = _window(a)
    for t, kind, text in bd.timeline(bd.load(d), lo, hi):
        print("[%s] %s %s" % (bd.clock(t), {"screen": "screen", "scene": "scene:"}.get(kind, "said:"), text))


def cmd_digest(a):
    path = Path(a.file).expanduser()
    if not path.is_file():
        sys.exit("No such file: %s" % path)
    d = bd.ensure(path, name=path.name, mime=None)
    if d is None:
        sys.exit("Not a video or audio file by its extension: %s" % path.name)
    s = bd.wait(d, a.wait, on_progress=lambda label: print(label, flush=True))
    print("Digest folder: %s (%s)" % (d, s.get("state")))
    if (d / "digest.md").is_file():
        print((d / "digest.md").read_text()[:6000])


def cmd_fetch(a):
    """A video link: its captions (when the site has them) become the transcript, so whisper is skipped."""
    import hashlib
    ytdlp = bd.tool("yt-dlp")
    if not ytdlp:
        sys.exit("yt-dlp is not installed (brew install yt-dlp, or pip install yt-dlp).")
    work = bd.cache_root() / ".fetch" / hashlib.sha256(a.url.encode()).hexdigest()[:16]
    work.mkdir(parents=True, exist_ok=True)
    videos = [p for p in work.iterdir() if p.suffix.lower() in bd.VIDEO_EXT | bd.AUDIO_EXT]
    if not videos:
        print("Downloading %s ..." % a.url, flush=True)
        done = __import__("subprocess").run(
            [ytdlp, "--no-playlist", "--no-progress", "-f", "bv*[height<=1080]+ba/b[height<=1080]/b",
             "--merge-output-format", "mp4", "--write-subs", "--write-auto-subs", "--ignore-errors",
             # Real English tracks only: "en.*" also matches every machine translation ("en-de"...), and YouTube
             # answers that many requests with 429.
             "--sub-langs", "en,en-US,en-GB,en-orig",
             "--sub-format", "vtt/best", "--convert-subs", "vtt", "-o", str(work / "%(title).80s [%(id)s].%(ext)s"),
             a.url], capture_output=True, text=True, timeout=3600)
        videos = [p for p in work.iterdir() if p.suffix.lower() in bd.VIDEO_EXT | bd.AUDIO_EXT]
        if not videos:
            sys.exit("yt-dlp could not download it: %s" % ((done.stderr or "").strip().splitlines()[-1:] or ["?"])[0])
    video = max(videos, key=lambda p: p.stat().st_size)
    subs = sorted(work.glob("*.vtt"), key=lambda p: (".en." not in p.name, len(p.name)))
    d = bd.ensure(video, name=video.stem, captions=subs[0] if subs else None)
    s = bd.wait(d, a.wait, on_progress=lambda label: print(label, flush=True))
    print("Digest folder: %s (%s)%s" % (d, s.get("state"), "; transcript from the site's captions" if subs else ""))
    if (d / "digest.md").is_file():
        print((d / "digest.md").read_text()[:6000])


def main(argv=None):
    p = argparse.ArgumentParser(prog="hm_media", description=__doc__.split("\n\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("status"); s.add_argument("dir"); s.set_defaults(fn=cmd_status)
    s = sub.add_parser("wait"); s.add_argument("dir"); s.add_argument("--timeout", type=float, default=600)
    s.set_defaults(fn=cmd_wait)
    s = sub.add_parser("at"); s.add_argument("dir"); s.add_argument("time"); s.set_defaults(fn=cmd_at)
    s = sub.add_parser("frames"); s.add_argument("dir"); s.add_argument("start"); s.add_argument("end")
    s.add_argument("--count", type=int, default=9); s.set_defaults(fn=cmd_frames)
    s = sub.add_parser("search"); s.add_argument("dir", nargs="?"); s.add_argument("words", nargs="+")
    s.add_argument("--all", action="store_true"); s.set_defaults(fn=cmd_search)
    for name, fn in (("transcript", cmd_transcript), ("text", cmd_text)):
        s = sub.add_parser(name); s.add_argument("dir"); s.add_argument("start", nargs="?"); s.add_argument("end", nargs="?")
        s.set_defaults(fn=fn)
    s = sub.add_parser("digest"); s.add_argument("file"); s.add_argument("--wait", type=float, default=900)
    s.set_defaults(fn=cmd_digest)
    s = sub.add_parser("fetch"); s.add_argument("url"); s.add_argument("--wait", type=float, default=1800)
    s.set_defaults(fn=cmd_fetch)
    a = p.parse_args(argv)
    if a.cmd == "search" and a.all and a.dir and not Path(a.dir).is_dir():
        a.words = [a.dir] + a.words
        a.dir = None
    try:
        a.fn(a)
    except ValueError as exc:
        sys.exit(str(exc))


if __name__ == "__main__":
    main()
