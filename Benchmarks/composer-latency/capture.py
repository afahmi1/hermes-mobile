"""Measure instrumented simulator builds produced with fixture.patch. See the incident note."""
import argparse
import io
import json
import pathlib
import plistlib
import struct
import subprocess
import threading
import time

import numpy as np
from PIL import Image


BUNDLE = "com.example.hermesmobile"


def command(*args):
    return subprocess.check_output(args, text=True).strip()


def capture(stream, frames):
    while header := stream.read(4):
        length, = struct.unpack(">I", header)
        encoded = stream.read(length)
        if len(encoded) != length:
            return
        received = time.monotonic()
        pixels = np.asarray(Image.open(io.BytesIO(encoded)).convert("RGB"))
        magenta = (pixels[:, :, 0] > 180) & (pixels[:, :, 2] > 180) & (pixels[:, :, 1] < 95)
        # Keyboard suggestions use the system text color. Restrict the marker to the composer
        # side of the screen and compare positions, so a moving caret cannot satisfy the check.
        height, width = magenta.shape
        magenta[:height // 2, :] = False
        magenta[:, :width // 5] = False
        frames.append((received, np.flatnonzero(magenta)))


def measure(sim, app, busy, output):
    def ctl(*args):
        return command("xcrun", "simctl", *args)

    def axe(*args):
        return command("axe", *args, "--udid", sim)

    with (app / "Info.plist").open("rb") as source:
        info = plistlib.load(source)
    if info["CFBundleIdentifier"] != BUNDLE:
        raise ValueError("Expected the instrumented Prometheus simulator app")
    name = f"{info['CFBundleVersion']}-{'busy' if busy else 'quiet'}"
    subprocess.run(["xcrun", "simctl", "terminate", sim, BUNDLE], capture_output=True)
    ctl("install", sim, str(app))
    documents = pathlib.Path(ctl("get_app_container", sim, BUNDLE, "data")) / "Documents"
    probe = documents / "input-probe.json"
    probe.unlink(missing_ok=True)
    rows = [{"id": i + 1, "role": "assistant" if i % 2 else "user",
             "content": f"Fixture row {i} " + ("Recorded progress. " * 40 if i % 2 else "Continue."),
             "timestamp": 1700000000 + i} for i in range(272)]
    fixture = documents / "input-session.json"
    fixture.write_text(json.dumps({"data": rows, "has_more": False, "next_offset": len(rows)}))
    launch = ctl("launch", sim, BUNDLE, "-HMDemo", "1", "-HMDemoLive", "1", "-HMInputProbe", "1",
                 "-HMInputBusy", str(int(busy)), "-HMOpenChat", "default/demo-thermocline", "-HMDemoFile", str(fixture))
    time.sleep(2)
    axe("tap", "--label", "Message Hermes", "--wait-timeout", "15")
    time.sleep(3)
    frames = []
    with subprocess.Popen(["axe", "stream-video", "--format", "raw", "--fps", "30", "--scale", "0.5",
                           "--quality", "90", "--udid", sim], stdout=subprocess.PIPE) as video:
        reader = threading.Thread(target=capture, args=(video.stdout, frames), daemon=True)
        reader.start()
        try:
            deadline = time.monotonic() + 8
            while not frames and time.monotonic() < deadline:
                time.sleep(.05)
            if not frames:
                raise RuntimeError("No simulator frames received")
            sampler = subprocess.Popen(["sample", launch.split()[-1], "8", "10", "-file", str(output / f"{name}-sample.txt")])
            trials = []
            for _ in range(8):
                baseline = frames[-1][1]
                start = time.monotonic()
                # Center of the test button in fixture.patch, in simulator points.
                axe("tap", "-x", "68", "-y", "166")
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    time.sleep(.1)
                    edits = json.loads(probe.read_text()) if probe.exists() else []
                    if edits and edits[-1]["tap"] >= start - .1:
                        edit = edits[-1]
                        if frames[-1][0] >= edit["change"] + .45:
                            added = np.setdiff1d(frames[-1][1], baseline, assume_unique=True)
                            if added.size > 100:
                                hits = [ts for ts, pixels in frames if ts >= edit["change"] and
                                        np.intersect1d(pixels, added, assume_unique=True).size >= .8 * added.size]
                                if hits:
                                    break
                else:
                    raise RuntimeError("No matching input change and visible glyph within 10 seconds")
                trials.append(dict(edit, first_capture=hits[0], glyph_pixel_gain=int(added.size)))
                time.sleep(.45)
            sampler.wait()
            (output / f"{name}.json").write_text(json.dumps(trials, indent=2))
        finally:
            video.terminate()
            video.wait()
            reader.join()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sim", required=True, help="Dedicated booted test simulator UDID")
    parser.add_argument("--app", required=True, type=pathlib.Path)
    parser.add_argument("--busy", action="store_true")
    parser.add_argument("--output", required=True, type=pathlib.Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    measure(args.sim, args.app, args.busy, args.output)
