#!/usr/bin/env python3
"""The wake phrase lesson with nothing pretended but the Mac and the voice: the app's own engine, wake model, center and
teaching screen on a simulator, and a `say` voice in place of the microphone.

    python3 Tests/UI/wake_lesson.py <new folder> --app <Debug Hermes.app> --udid <simulator> [--voice Daniel]

`HMUIWakePhraseTests.testALessonWithTheRealModel` does the tapping: two takes while the wake phrase is off, then the switch,
then three more while it listens, with the phrase said all along. What is checked here is what came out of it: no
conversation before the last take, one arming only, a wake right after, nothing he taught in any request, no sound left on
the phone. About three minutes. It removes the app and its data from that simulator first.
"""
import argparse
import array
import json
import os
import plistlib
import random
import re
import subprocess
import sys
import threading
import time
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
BUNDLE = "com.example.hermesmobile"
TEST = "testALessonWithTheRealModel"
RATE = 16_000
#: Quiet at the start of every arming: the lesson is open before the phrase is said, and empty takes are part of the test.
LEAD = 22
BOT = dict(id="default", name="Atlas", blurb="", model="a-model", provider="anthropic", reachable=True, front=True, skills=[], fallbacks=[])
ANSWERS = {
    "/m/ping": dict(ok=True, app="hermes-mobile-bridge", version=1),
    "/m/capabilities": dict(features=["voice_v1", "standby_v1", "standby_config_v1", "standby_diagnostics_v1"], device_id="sim", manage_devices=False),
    "/m/bots": dict(bots=[BOT]), "/m/sessions": dict(data=[], next=None), "/m/health": dict(ok=True, phase="running", version="1"),
    "/m/standby/config": dict(v=1, tuning={}), "/m/diagnostics/standby": dict(ok=True), "/m/diagnostics/voice": dict(ok=True),
}


def run(*command, **more):
    return subprocess.run([str(c) for c in command], check=True, text=True, capture_output=True, **more).stdout.strip()


def say_it(folder, voice):
    """The phrase at three speeds, thirty times, with two seconds of a quiet room between."""
    rng, takes = random.Random(1), []
    quiet = lambda seconds: array.array("h", (rng.randrange(-12, 13) for _ in range(int(seconds * RATE))))
    for speed in (160, 180, 200):
        path = folder / f"take-{speed}.wav"
        run("say", "-v", voice, "-r", speed, "-o", path, f"--data-format=LEI16@{RATE}", "Hey Prometheus")
        with wave.open(str(path)) as w:
            clip = array.array("h", w.readframes(w.getnframes()))
        loud = [i for i in range(0, len(clip) - 160, 160) if max(map(abs, clip[i:i + 160])) > 300]
        takes.append(clip[loud[0]:loud[-1] + 160])
    sound = quiet(LEAD)
    for index in range(30):
        sound += quiet(1) + takes[index % 3] + quiet(1)
    out = folder / "voice.wav"
    with wave.open(str(out), "wb") as w:
        w.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
        w.writeframes(sound.tobytes())
    return out


class Mac(ThreadingHTTPServer):
    """Lists the wake phrase and little else, and keeps every request."""
    daemon_threads = True

    def __init__(self):
        requests = self.requests = []

        class Answer(BaseHTTPRequestHandler):
            def go(self):
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode("utf-8", "replace")
                requests.append(dict(at=time.time(), path=self.path, body=body))
                answer = ANSWERS.get(self.path.split("?")[0])
                data = json.dumps(answer or dict(error="not here")).encode()
                self.send_response(200 if answer else 404)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = go

            def log_message(self, format, *args):
                pass

        super().__init__(("127.0.0.1", 0), Answer)
        threading.Thread(target=self.serve_forever, daemon=True).start()


def install(args):
    """A new copy of the app with the models where it keeps them. Its data folder."""
    run("xcrun", "simctl", "bootstatus", args.udid, "-b")
    assert subprocess.run(["bash", REPO / "Tests/UI/sim-free.sh", args.udid]).returncode == 0, "another run has this simulator"
    subprocess.run(["xcrun", "simctl", "uninstall", args.udid, BUNDLE], capture_output=True)
    run("xcrun", "simctl", "install", args.udid, args.app)
    run("xcrun", "simctl", "privacy", args.udid, "grant", "microphone", BUNDLE)
    data = Path(run("xcrun", "simctl", "get_app_container", args.udid, BUNDLE, "data"))
    for model, place in (("ctc", "WakeModels"), ("vad", "WakeModels"), ("parakeet-eou", "Models")):
        assert (args.models / model).is_dir(), f"no copy of the {model} model in {args.models}"
        home = data / "Library/Application Support/Voice" / place
        home.mkdir(parents=True, exist_ok=True)
        run("cp", "-cR", args.models / model, home / model)
    return data


def lesson(args, mac, sound):
    """The taps. True when they all went as expected, and when each take began."""
    env = dict(os.environ, TEST_RUNNER_HM_LESSON_MAC=f"http://127.0.0.1:{mac.server_port}", TEST_RUNNER_HM_LESSON_VOICE=str(sound))
    run("xcodegen", "generate", cwd=REPO / "Tests/UI")
    with open(args.out / "ui.log", "w") as log:
        subprocess.run(["xcodebuild", "test", "-project", "Tests/UI/HMUITests.xcodeproj", "-scheme", "HMUITests", "-destination", f"id={args.udid}",
                        "-parallel-testing-enabled", "NO", "-derivedDataPath", str(args.derived or args.out / "tests"),
                        f"-only-testing:HMUITests/HMUIWakePhraseTests/{TEST}"], cwd=REPO, env=env, stdout=log, stderr=subprocess.STDOUT)
    text = (args.out / "ui.log").read_text(errors="replace")
    return f"{TEST}]' passed" in text, [float(at) for at in re.findall(r"^LESSON take \d at ([\d.]+)", text, re.M)]


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("out", type=Path)
    p.add_argument("--app", type=Path, required=True)
    p.add_argument("--udid", required=True)
    p.add_argument("--voice", default="Samantha", help="a voice of `say`")
    p.add_argument("--models", type=Path, default=Path.home() / ".hermes/cache/scratch/wake-probe/models", help="copies of ctc, vad and parakeet-eou")
    p.add_argument("--derived", type=Path, help="derived data of the UI tests, to build them only once")
    args = p.parse_args()
    args.out = args.out.resolve()
    args.out.mkdir(parents=True)
    mac = Mac()
    data = install(args)
    tapped, takes = lesson(args, mac, say_it(args.out, args.voice))
    subprocess.run(["xcrun", "simctl", "terminate", args.udid, BUNDLE], capture_output=True)
    time.sleep(2)  # the preferences reach the file
    mac.shutdown()
    learned = plistlib.loads((data / f"Library/Preferences/{BUNDLE}.plist").read_bytes()).get("hm.standby.takes", [])
    rows = [row for r in mac.requests if r["path"] == "/m/diagnostics/standby" for row in json.loads(r["body"])["rows"]]
    kinds = [row["e"] for row in rows]
    talks = [r["at"] for r in mac.requests if r["path"] == "/m/voice/sessions"]
    sent = "\n".join(r["path"] + " " + r["body"] for r in mac.requests).lower()
    words = {word for take in learned for word in take.split() if len(word) > 3}
    checks = {
        "every tap did what it should": tapped,
        "five good takes": len(learned) == 5,
        "nothing started before the last take": bool(talks and takes) and min(talks) > takes[-1],
        "one arming, and the lesson read that one": kinds.count("arm") == 1 and any(row["e"] == "pause" and row.get("why") == "borrower" for row in rows),
        "the phrase woke it right after": "wake" in kinds,
        "nothing he taught was sent": bool(words) and not any(word in sent for word in words),
        "no sound was kept": not [f for f in data.rglob("*") if f.suffix in (".wav", ".caf", ".m4a", ".pcm")],
    }
    print(json.dumps(dict(voice=args.voice, learned=learned, takes=len(takes), requests=len(mac.requests), rows=kinds, checks=checks), indent=1))
    return 0 if all(checks.values()) else 1


if __name__ == "__main__":
    sys.exit(main())
