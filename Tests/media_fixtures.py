"""Synthesized media for the universal-media tests: every fixture is made here with ffmpeg (plus Pillow for screen
text and macOS `say` for speech), so nothing large is committed and each test builds exactly what it needs.

Run directly to build the acceptance recording:
    "$PY" Tests/media_fixtures.py acceptance <out dir> [--seconds 600] [--size 3840x2160]

The screen recording is a fake browser session. Its slides change at scripted times; a clock in the corner ticks
every second like a real status bar (so near-duplicate removal is exercised); the narrator never says the URLs,
so a model can only answer "what URL is on screen" from the frames or their OCR.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

FFMPEG = shutil.which("ffmpeg")
FFPROBE = shutil.which("ffprobe")
SAY = shutil.which("say")


def have_ffmpeg():
    return bool(FFMPEG and FFPROBE)


def _run(args, **kw):
    subprocess.run(args, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, **kw)


def _font(size, mono=False):
    from PIL import ImageFont
    for name in (("/System/Library/Fonts/SFNSMono.ttf", "/System/Library/Fonts/Menlo.ttc") if mono else
                 ("/System/Library/Fonts/SFNS.ttf", "/System/Library/Fonts/Helvetica.ttc")) + (
            "C:/Windows/Fonts/consola.ttf", "C:/Windows/Fonts/segoeui.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"):
        try:
            return ImageFont.truetype(name, size)
        except OSError:
            continue
    return ImageFont.load_default()


# The acceptance script: (start second, url, title, body lines). The answer to "what happens at 4:20 and what URL is
# on screen" is the deploy of release 4.20 at the URL below; the slides on either side are distractors.
ACCEPTANCE_SLIDES = [
    (0, "https://atlas-demo.dev/", "Atlas dashboard", ["Welcome back, Robin", "3 builds running", "No alerts"]),
    (45, "https://atlas-demo.dev/projects/orbit", "Project Orbit", ["Branch: main", "Last commit: fix login race",
                                                                       "Tests: 412 passed"]),
    (120, "https://docs.atlas-demo.dev/guides/rollbacks", "Guide: rollbacks", ["Step 1: pick the release",
                                                                                "Step 2: confirm the rollback"]),
    (205, "https://atlas-demo.dev/projects/orbit/settings", "Orbit settings", ["Region: eu-west-2",
                                                                                 "Auto deploy: off"]),
    (230, "https://atlas-demo.dev/releases/v4-19?build=7702", "Release 4.19 (draft)", ["Status: waiting for review",
                                                                                        "Reviewer: Sam"]),
    (258, "https://atlas-demo.dev/releases/v4-20?build=7731", "Release 4.20 deployed", ["DEPLOY SUCCEEDED",
                                                                                         "Live in 3 regions",
                                                                                         "Took 41 seconds"]),
    (290, "https://status.atlas-demo.dev/incidents/none", "Status page", ["All systems operational"]),
    (360, "https://atlas-demo.dev/billing/invoices/2026-11", "Invoices", ["November: $1,204.18", "Paid"]),
    (430, "https://mail.atlas-demo.dev/inbox", "Inbox", ["Re: launch checklist", "Lunch on Friday?"]),
    (520, "https://atlas-demo.dev/logout", "Signed out", ["See you soon"]),
]
ACCEPTANCE_SPEECH = [
    (3, "Okay, this is a quick walk through of the Atlas dashboard."),
    (47, "Here is project Orbit. All four hundred and twelve tests are passing."),
    (122, "Before we ship, let me show the rollback guide in case anything breaks."),
    (232, "The previous release is still a draft, so I will skip it."),
    (256, "Now I press the deploy button, and the release goes live in all three regions."),
    (292, "The status page shows everything is operational."),
    (362, "Quick look at billing for November."),
    (432, "And finally my inbox, nothing urgent."),
    (522, "That is it, signing out."),
]


def _slide(size, url, title, lines):
    """A browser-like frame: address bar with the URL, a title and body text. Returns a Pillow image."""
    from PIL import Image, ImageDraw
    w, h = size
    s = w / 1920
    img = Image.new("RGB", size, (246, 247, 249))
    d = ImageDraw.Draw(img)
    d.rectangle([0, 0, w, int(110 * s)], fill=(222, 225, 230))
    for i, c in enumerate(((255, 95, 86), (255, 189, 46), (39, 201, 63))):
        x = int((30 + i * 34) * s)
        d.ellipse([x, int(40 * s), x + int(22 * s), int(62 * s)], fill=c)
    d.rounded_rectangle([int(170 * s), int(28 * s), int(1700 * s), int(82 * s)], radius=int(14 * s), fill=(255, 255, 255))
    d.text((int(195 * s), int(36 * s)), url, fill=(30, 30, 30), font=_font(int(30 * s), mono=True))
    d.text((int(120 * s), int(200 * s)), title, fill=(20, 20, 30), font=_font(int(72 * s)))
    for i, line in enumerate(lines):
        d.text((int(120 * s), int((330 + i * 80) * s)), line, fill=(60, 64, 72), font=_font(int(48 * s)))
    return img


def _speech_track(lines, seconds, out, workdir):
    """One audio track with each line spoken at its time (macOS `say`), silence elsewhere. None without `say`."""
    if not SAY:
        return None
    inputs, filters = [], []
    for i, (at, text) in enumerate(lines):
        aiff = Path(workdir) / ("line%d.aiff" % i)
        _run([SAY, "-v", "Samantha", "-o", str(aiff), text])
        inputs += ["-i", str(aiff)]
        filters.append("[%d:a]aresample=48000,adelay=%d:all=1[a%d]" % (i, int(at * 1000), i))
    mix = "".join("[a%d]" % i for i in range(len(lines)))
    filters.append("%samix=inputs=%d:normalize=0:duration=longest,apad=whole_dur=%d[out]" % (mix, len(lines), seconds))
    _run([FFMPEG, "-y", "-v", "error", *inputs, "-filter_complex", ";".join(filters), "-map", "[out]",
          "-t", str(seconds), "-ac", "1", "-c:a", "aac", "-b:a", "96k", str(out)])
    return out


def screen_recording(out, seconds=600, size=(3840, 2160), slides=None, speech=None, fps=30, codec="hevc"):
    """A screen recording: slides at scripted times, a status-bar clock ticking every second, optional narration.
    Frames are rendered once per second and piped raw; ffmpeg holds each for a second at `fps`."""
    from PIL import ImageDraw
    slides = ACCEPTANCE_SLIDES if slides is None else slides
    speech = ACCEPTANCE_SPEECH if speech is None else speech
    out = Path(out)
    with tempfile.TemporaryDirectory() as work:
        audio = _speech_track([s for s in speech if s[0] < seconds], seconds, Path(work) / "speech.m4a", work) \
            if speech else None
        enc = ["-c:v", "hevc_videotoolbox", "-q:v", "55", "-tag:v", "hvc1"] if codec == "hevc" and sys.platform == "darwin" \
            else ["-c:v", "libx264", "-preset", "veryfast", "-crf", "23"]
        cmd = [FFMPEG, "-y", "-v", "error", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", "%dx%d" % size, "-r", "1",
               "-i", "-"]
        if audio:
            cmd += ["-i", str(audio)]
        cmd += ["-vf", "fps=%d" % fps, *enc, "-pix_fmt", "yuv420p", "-t", str(seconds)]
        cmd += (["-c:a", "copy", "-shortest"] if audio else [])
        cmd += ["-movflags", "+faststart", str(out)]
        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stderr=subprocess.PIPE)
        cache = {}
        clock_font = _font(int(26 * size[0] / 1920), mono=True)
        for sec in range(seconds):
            current = max((s for s in slides if s[0] <= sec), key=lambda s: s[0])
            if current[0] not in cache:
                cache[current[0]] = _slide(size, *current[1:])
            frame = cache[current[0]].copy()
            d = ImageDraw.Draw(frame)
            d.text((int(size[0] * 0.90), int(size[1] * 0.95)), "%02d:%02d" % (9 + sec // 3600, sec // 60 % 60),
                   fill=(90, 90, 90), font=clock_font)
            d.text((int(size[0] * 0.95), int(size[1] * 0.95)), ":%02d" % (sec % 60), fill=(90, 90, 90), font=clock_font)
            proc.stdin.write(frame.tobytes())
        proc.stdin.close()
        err = proc.stderr.read()
        if proc.wait() != 0:
            raise RuntimeError(err.decode(errors="replace")[-800:])
    return out


def long_video(out, seconds=7200, with_audio=True):
    """A very long, tiny video (test pattern at 1 fps, 160x90) with a tone: fast to make, slow to read naively."""
    cmd = [FFMPEG, "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=1:duration=%d" % seconds]
    if with_audio:
        cmd += ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=16000:duration=%d" % seconds, "-c:a", "aac",
                "-b:a", "16k"]
    cmd += ["-c:v", "libx264", "-preset", "ultrafast", "-g", "60", "-pix_fmt", "yuv420p", str(out)]
    _run(cmd)
    return Path(out)


def silent_video(out, seconds=8, tag=None):
    """Video with no audio stream at all. A tag (any text) makes its bytes, hence its digest, unique."""
    _run([FFMPEG, "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=%d" % seconds,
          "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
          *(["-metadata", "comment=%s" % tag] if tag else []), str(out)])
    return Path(out)


def speech_audio(out, text="The meeting moved to Thursday at three. Bring the launch checklist.", lead=0.5):
    """Spoken audio in the container `out`'s extension picks (.m4a .mp3 .caf .wav). None without `say`."""
    if not SAY:
        return None
    out = Path(out)
    with tempfile.TemporaryDirectory() as work:
        aiff = Path(work) / "s.aiff"
        _run([SAY, "-v", "Samantha", "-o", str(aiff), text])
        codec = {".m4a": ["-c:a", "aac", "-b:a", "64k"], ".mp3": ["-c:a", "libmp3lame", "-b:a", "64k"],
                 ".caf": ["-c:a", "alac", "-f", "caf"], ".wav": ["-c:a", "pcm_s16le"]}[out.suffix.lower()]
        _run([FFMPEG, "-y", "-v", "error", "-i", str(aiff), "-af", "adelay=%d:all=1" % int(lead * 1000), *codec,
              str(out)])
    return out


def music_audio(out, seconds=20):
    """Instrumental only: a chord progression with harmonics, a plucked envelope and a soft kick on each beat.
    There is no speech to transcribe."""
    import wave
    import numpy as np
    rate = 44100
    t = np.arange(seconds * rate) / rate
    notes = [(261.6, 329.6, 392.0), (220.0, 261.6, 329.6), (174.6, 220.0, 261.6), (196.0, 246.9, 293.7)]
    signal = np.zeros_like(t)
    for bar in range(seconds // 2):
        chord = notes[bar % len(notes)]
        span = (t >= bar * 2) & (t < bar * 2 + 2)
        local = t[span] - bar * 2
        envelope = np.exp(-1.5 * (local % 0.5))
        for f in chord:
            signal[span] += envelope * (np.sin(2 * np.pi * f * local) + 0.3 * np.sin(4 * np.pi * f * local))
    beat = t % 0.5
    signal += 0.6 * np.exp(-30 * beat) * np.sin(2 * np.pi * 60 * beat)
    pcm = (0.25 * signal / np.abs(signal).max() * 32767).astype("<i2")
    with tempfile.TemporaryDirectory() as work:
        raw = Path(work) / "music.wav"
        with wave.open(str(raw), "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(rate)
            w.writeframes(pcm.tobytes())
        codec = ["-c:a", "aac", "-b:a", "96k"] if str(out).endswith(".m4a") else ["-c:a", "libmp3lame", "-b:a", "96k"]
        _run([FFMPEG, "-y", "-v", "error", "-i", str(raw), *codec, str(out)])
    return Path(out)


def vfr_video(out):
    """Variable frame rate: frames held 0.1 s, 2 s, 0.05 s... like an iPhone screen recording. Each frame shows its
    own presentation time, so a test can check that sampled timestamps come from PTS, not frame index."""
    from PIL import Image, ImageDraw
    durations = [0.1, 2.0, 0.05, 0.05, 3.0, 0.5, 1.0, 0.033, 4.0, 0.25]
    with tempfile.TemporaryDirectory() as work:
        lines, t = [], 0.0
        for i, dur in enumerate(durations):
            img = Image.new("RGB", (320, 180), (20 * i, 40, 200 - 15 * i))
            ImageDraw.Draw(img).text((20, 70), "T=%.3f" % t, fill=(255, 255, 255), font=_font(36, mono=True))
            p = Path(work) / ("f%02d.png" % i)
            img.save(p)
            lines += ["file '%s'" % p, "duration %s" % dur]
            t += dur
        lines.append("file '%s'" % (Path(work) / ("f%02d.png" % (len(durations) - 1))))
        listing = Path(work) / "list.txt"
        listing.write_text("\n".join(lines) + "\n")
        _run([FFMPEG, "-y", "-v", "error", "-f", "concat", "-safe", "0", "-i", str(listing), "-fps_mode", "vfr",
              "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-video_track_timescale", "600",
              str(out)])
    return Path(out), durations


def hdr_video(out, transfer="smpte2084", seconds=3):
    """10-bit HEVC tagged HDR (PQ by default; 'arib-std-b67' for HLG, the iPhone's default)."""
    _run([FFMPEG, "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=%d" % seconds,
          "-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p10le", "-tag:v", "hvc1",
          "-x265-params", "log-level=error:colorprim=bt2020:transfer=%s:colormatrix=bt2020nc" % transfer,
          "-color_primaries", "bt2020", "-color_trc", transfer, "-colorspace", "bt2020nc", str(out)])
    return Path(out)


def rotated_video(out, degrees=90, seconds=3):
    """A portrait phone video: landscape pixels with a display matrix that rotates them."""
    with tempfile.TemporaryDirectory() as work:
        plain = Path(work) / "plain.mp4"
        _run([FFMPEG, "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=%d" % seconds,
              "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", str(plain)])
        _run([FFMPEG, "-y", "-v", "error", "-display_rotation:v:0", str(degrees), "-i", str(plain), "-c", "copy",
              str(out)])
    return Path(out)


def truncated_video(out, keep=0.6, moov_first=False):
    """An upload cut off partway. moov_first=False loses the index (moov at the end): nothing is decodable by the
    book. moov_first=True keeps the index but loses the tail of the media data."""
    with tempfile.TemporaryDirectory() as work:
        full = Path(work) / "full.mp4"
        _run([FFMPEG, "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=10",
              "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
              *(["-movflags", "+faststart"] if moov_first else []), str(full)])
        data = full.read_bytes()
        Path(out).write_bytes(data[:int(len(data) * keep)])
    return Path(out)


def stream_facts(path):
    done = subprocess.run([FFPROBE, "-v", "quiet", "-print_format", "json", "-show_streams", "-show_format", str(path)],
                          capture_output=True, text=True)
    return json.loads(done.stdout or "{}")


if __name__ == "__main__":
    import argparse
    p = argparse.ArgumentParser()
    p.add_argument("what", choices=["acceptance", "all"])
    p.add_argument("out")
    p.add_argument("--seconds", type=int, default=600)
    p.add_argument("--size", default="3840x2160")
    a = p.parse_args()
    d = Path(a.out)
    d.mkdir(parents=True, exist_ok=True)
    w, h = (int(x) for x in a.size.split("x"))
    target = d / ("screen-%dx%d-%ds.mp4" % (w, h, a.seconds))
    if not target.is_file():
        screen_recording(target, seconds=a.seconds, size=(w, h))
    print(target, os.path.getsize(target))
    if a.what == "all":
        for name, fn in (("long-2h.mp4", lambda p: long_video(p)), ("silent.mp4", silent_video),
                         ("memo.m4a", speech_audio), ("memo.mp3", speech_audio), ("memo.caf", speech_audio),
                         ("music.m4a", music_audio), ("hdr-pq.mp4", hdr_video),
                         ("hdr-hlg.mp4", lambda p: hdr_video(p, "arib-std-b67")), ("rotated.mp4", rotated_video),
                         ("truncated-moov.mp4", truncated_video),
                         ("truncated-tail.mp4", lambda p: truncated_video(p, moov_first=True))):
            if not (d / name).is_file() or not (d / name).stat().st_size:
                fn(d / name)
            print(d / name, os.path.getsize(d / name))
        print(vfr_video(d / "vfr.mp4")[0])
        (d / "zero.mp4").write_bytes(b"")
