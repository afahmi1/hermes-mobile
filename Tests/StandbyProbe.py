#!/usr/bin/env python3
"""Standby on the QA simulator: the real center, engine and audio session, with a file in place of the voice.

    Tests/StandbyProbe.py OUT --app <Debug Hermes.app> --udid "$(bash Tests/qa-sim.sh)" [--case wake ...] [--repeat N]

The app hears a 16 kHz mono WAV of seeded noise at the microphone's own pace. Every slice of it is different, so a lost
or repeated sample changes the sum of what a conversation reads. Needs no Mac, no models and no speech service.
wake: a scripted wake at 3 s, a conversation that reads 2.0 s across it, listening again.
interruption: iOS takes the microphone at 2 s, gives it back 2 s later, and a wake still lands after that. The rows say what
iOS said, and that the session was activated before the one new engine started. The simulator cannot refuse either call.
background: another app comes to the front. Standby goes on, and its heartbeats pass the contract's field lists.
away: the interruption of case two, with another app in front all the while.
joined: everything at once (Tests/standby_joined.py). The app hears speech, the real detector finds the taught phrase in it,
and two spoken questions are answered out loud by a scratch bridge. The player has the "I heard you" sound within 0.5 s of
each wake. OUT has to be under ~/.hermes/cache/scratch, and --models names copies of the wake and voice models. It takes
two and a half minutes and runs only when asked for.
deadmac: `joined` with a Mac that answers nothing from before the first wake until 30 s after it. That wake is over after 8 s
with two falling notes, after the rising ones at the wake, and the second one is an ordinary conversation. Needs what
`joined` needs.
lostquestion: `joined` with a Mac that falls silent when his first question comes in, and never answers it. That conversation
is over 8 s after the question was handed over, with the falling notes. The Mac works again after it and gets no late copy of
the question in 30 s, and the second wake is an ordinary conversation. Needs what `joined` needs.
"""
import argparse
import array
import hashlib
import json
import os
from pathlib import Path
import random
import re
import subprocess
import sys
import time
import wave

ROOT = Path(__file__).resolve().parent.parent
RATE = 16_000

sys.path.insert(0, str(ROOT / "Bridge"))
from bridge_diagnostics import STANDBY_ADDED, clean_standby  # noqa: E402


def noise(path, seconds=25):
    rng = random.Random(20261224)
    samples = array.array("h", (rng.randrange(1, 3000) * rng.choice((-1, 1)) for _ in range(seconds * RATE)))
    with wave.open(str(path), "wb") as out:
        out.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
        out.writeframes(samples.tobytes())
    return samples


def slice_sum(samples, start, count):
    part = array.array("h", (samples[i % len(samples)] for i in range(start, start + count)))
    return hashlib.sha256(part.tobytes()).hexdigest()


def contract():
    """Section 10 as data: the fields of each event and the fixed values of a field."""
    text = (ROOT / "docs/voice/STANDBY.md").read_text().split("\n## 10.")[1].split("\n## 11.")[0]
    text = re.sub(r"\n +(?=[^ \-])", " ", text)
    fields, values = {}, {}
    ports = set(re.findall(r"`([^`]+)`", re.search(r"^- `out` and `in` are port types.*$", text, re.M)[0].split(":")[1]))
    for line in text.splitlines():
        if not line.startswith("  - `"):
            continue
        head, rest = line.split(":", 1)
        for event in re.findall(r"`([^`]+)`", re.sub(r"\([^)]*\)", "", head)):
            fields[event] = set(re.findall(r"`([^`]+)`", re.sub(r"\([^)]*\)", "", rest)))
            for name, inside in re.findall(r"`([a-z0-9_]+)` \(([^)]*)\)", rest):
                if fixed := set(re.findall(r"`([^`]+)`", inside)):
                    values[event, name] = fixed
    assert len(fields) == 11 and len(ports) == 15, (fields, ports)
    return fields, values, ports


def version_2(fields, values):
    """The same with what version 2 adds (docs/voice/bridge.md), from the lists the bridge itself uses."""
    words = {(event, name): values.get((event, name), set()) | rule for event, rules in STANDBY_ADDED.items()
             for name, rule in rules.items() if isinstance(rule, frozenset)}
    return {event: fields.get(event, set()) | set(STANDBY_ADDED.get(event, ())) for event in {*fields, *STANDBY_ADDED}}, {**values, **words}


def check_batch(body, rules):
    fields, values, ports = rules
    assert set(body) == {"v", "arm", "version", "build", "rows"} and body["v"] in (1, 2), body
    if body["v"] == 2:
        fields, values = version_2(fields, values)
    assert 0 < len(body["rows"]) <= 24 and len(json.dumps(body, separators=(",", ":"))) < 4096
    assert clean_standby(json.loads(json.dumps(body)), time.time()), ("the bridge refuses it", body)
    for row in body["rows"]:
        event = row["e"]
        assert isinstance(row["t"], int) and event in fields, row
        assert set(row) - {"t", "e"} <= fields[event], (event, set(row) - fields[event])
        for name, value in row.items():
            if name in ("out", "in"):
                assert value in ports, row
            elif (event, name) in values:
                assert set(value if isinstance(value, list) else [value]) <= values[event, name], row
            elif name not in ("e", "recipe", "fourcc", "state"):
                assert isinstance(value, (int, float)), f"{event}.{name} is text"


class App:
    """The app with its console. `lines` are the `HMStandby {json}` ones."""

    def __init__(self, args, out, wav, flags, env=None):
        self.udid, self.bundle, self.log = args.udid, args.bundle, out / "app.log"
        command = ["xcrun", "simctl", "launch", "--terminate-running-process", "--console", args.udid, args.bundle,
                   "-HMNoWhatsNew", "1", *flags]
        env = {**os.environ, "SIMCTL_CHILD_HMStandbyWav": str(wav), **(env or {})}
        self.handle = self.log.open("w")
        self.proc = subprocess.Popen(command, env=env, stdout=self.handle, stderr=subprocess.STDOUT)

    @property
    def lines(self):
        found = re.findall(r"^.*?HMStandby (\{.*\})\s*$", self.log.read_text(errors="replace"), re.M)
        return [json.loads(text) for text in found]

    def of(self, event):
        return [line for line in self.lines if line["e"] == event]

    @property
    def states(self):
        return [line["s"] + ("/" + line["why"] if "why" in line else "") for line in self.of("state")]

    def wait(self, what, done, seconds=30):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if done():
                return
            assert self.proc.poll() is None, f"The app ended while waiting for {what}; see {self.log}"
            time.sleep(0.1)
        raise AssertionError(f"No {what} in {seconds} s: states {self.states}; see {self.log}")

    def close(self):
        subprocess.run(["xcrun", "simctl", "terminate", self.udid, self.bundle], capture_output=True)
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
        self.handle.close()


def check_audio(app, samples):
    """Every conversation read exactly the file's samples from 200 ms before the phrase end on."""
    wakes, reads = app.of("wake"), app.of("audio")
    for wake, read in zip(wakes, reads):
        assert read["from"] == wake["phrase_end"] - RATE // 5 and read["count"] == 2 * RATE, read
        assert read["sha256"] == slice_sum(samples, read["from"], read["count"]), f"not the file's samples: {read}"
    return len(reads)


def starts_with(app, expected):
    return app.states[:len(expected)] == expected


def wake(app, samples, rules):
    expected = ["off", "arming", "listening", "conversation", "listening"]
    app.wait("wake and return", lambda: len(app.states) >= 5 and app.of("audio"))
    assert starts_with(app, expected), app.states
    app.wait("second wake", lambda: len(app.of("audio")) >= 2)
    return f"states {' '.join(expected)}; {check_audio(app, samples)} conversations read 32000 exact samples"


def interruption(app, samples, rules):
    expected = ["off", "arming", "listening", "paused/interrupted", "listening", "conversation", "listening"]
    app.wait("wake after the interruption", lambda: len(app.states) >= 7 and app.of("audio"))
    assert starts_with(app, expected), app.states
    app.wait("rows", lambda: any(row["e"] == "conv" for batch in app.of("batch") for row in batch["body"]["rows"]))
    rows = lambda event: [row for batch in app.of("batch") for row in batch["body"]["rows"] if row["e"] == event]
    assert [(row["step"], row["ok"], row["n"]) for row in rows("resume")] == [(0, True, 1)], rows("resume")
    assert [(row["call"], row["ok"], row["n"]) for row in rows("try")] == [("activate", True, 1), ("start", True, 1)], rows("try")
    said = [row for row in rows("intr") if "old" in row]
    assert [(row["old"], row["n"], row.get("resume")) for row in said] == [("began", 1, None), ("ended", 1, True)], rows("intr")
    check_audio(app, samples)
    took = {row["call"]: row["ms"] for row in rows("try")}
    return f"states {' '.join(expected)}; activate then start, {took} ms; the wake after it read exact samples"


def another_app(app):
    app.wait("listening", lambda: "listening" in app.states)
    subprocess.run(["xcrun", "simctl", "launch", app.udid, "com.apple.Preferences"], check=True, capture_output=True)


def background(app, samples, rules):
    another_app(app)
    away = lambda event: [line for line in app.of(event) if line["app"] == "background"]
    beats = lambda: [row for line in away("batch") for row in line["body"]["rows"] if row["e"] == "beat"]
    app.wait("wake and heartbeats in the background", lambda: len(beats()) >= 8 and len(away("audio")) >= 2, 60)
    assert {"conversation", "listening"} <= {line["s"] for line in away("state")}, app.states
    assert not any(state.startswith(("paused", "failed", "off")) for state in app.states[1:]), app.states
    assert all(beat["bufs"] > 0 and beat["zero_bufs"] == 0 for beat in beats()), beats()
    check_audio(app, samples)
    return f"{len(beats())} heartbeats and {len(away('audio'))} conversations in the background; last beat {json.dumps(beats()[-1])}"


def away(app, samples, rules):
    another_app(app)
    def since():
        """The states from the interruption on, if another app was in front by then."""
        lines = app.of("state")
        cut = [i for i, line in enumerate(lines) if line.get("why") == "interrupted" and line["app"] == "background"]
        return lines[cut[0] - 1:] if cut else []
    app.wait("interruption in the background", since, 60)
    paused = since()[1]
    app.wait("wake after it", lambda: any(line["t"] > paused["t"] + 2000 for line in app.of("wake")) and
             app.of("audio")[-1]["t"] > app.of("wake")[-1]["t"], 60)
    before, _, back = since()[:3]
    assert back["s"] == before["s"] in ("listening", "conversation"), "it goes on with what it was doing"
    check_audio(app, samples)
    return (f"interrupted with another app in front, {back['s']} again {back['t'] - paused['t'] - 2000} ms after it ended; "
            "the wake after it read exact samples")


CASES = {
    "wake": (wake, ["-HMStandbyScriptWake", "3"]),
    "interruption": (interruption, ["-HMStandbyScriptWake", "3", "-HMStandbyInterruptAt", "2"]),
    "background": (background, ["-HMStandbyScriptWake", "5", "-HMStandbyBeat", "2"]),
    "away": (away, ["-HMStandbyScriptWake", "4", "-HMStandbyInterruptAt", "15"]),
}


JOINED = ("joined", "deadmac", "lostquestion")


def run_joined(args, out, rules, name):
    import standby_joined as chain
    recording = args.out / "recording"
    if not recording.exists():
        chain.install_models(args)
        chain.recording.build(recording)
    marks = json.loads((recording / "marks.json").read_text())
    mac = chain.Mac(out, chain.bridge_python(), *(["lose"] if name == "lostquestion" else []))
    try:
        app = App(args, out, recording / "recording.wav", chain.FLAGS,
                  {**mac.app_env, "SIMCTL_CHILD_HMStandbyTakes": str(recording / "takes")})
        try:
            return chain.joined(app, mac, args, marks, rules, check_batch, another_app, name)
        finally:
            subprocess.run(["xcrun", "simctl", "io", args.udid, "screenshot", str(out / "screen.png")], capture_output=True)
            app.close()
    finally:
        mac.close()


def ui_tests_run():
    """By the programs that run. A shell that waits for a test run, or starts one later, has the same names in its text."""
    for line in subprocess.run(["ps", "-axo", "pid=,comm="], capture_output=True, text=True, check=True).stdout.splitlines():
        pid, _, program = line.strip().partition(" ")
        name = program.strip().rsplit("/", 1)[-1]
        if name == "HMUITests-Runner" or name == "xcodebuild" and re.search(
                r" test( |-|$)", subprocess.run(["ps", "-o", "args=", "-p", pid], capture_output=True, text=True).stdout.strip()):
            return True
    return False


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("out", type=Path)
    p.add_argument("--app", type=Path, required=True)
    p.add_argument("--udid", required=True)
    p.add_argument("--case", action="append", choices=[*CASES, *JOINED])
    p.add_argument("--repeat", type=int, default=1, help="run the cases this many times, one after the other")
    p.add_argument("--models", type=Path, default=Path.home() / ".hermes/cache/scratch/wake-probe/models",
                   help="joined, deadmac, lostquestion: a folder with ctc/, vad/ and parakeet-eou/, copied into the app if it has none")
    p.add_argument("--front", action="store_true", help="joined, deadmac, lostquestion: keep Prometheus on the screen")
    args = p.parse_args()
    if ui_tests_run():
        sys.exit("The simulator is busy with a test run")
    args.out = args.out.resolve()
    args.out.mkdir(parents=True)
    args.bundle = subprocess.run(["plutil", "-extract", "CFBundleIdentifier", "raw", str(args.app / "Info.plist")],
                                 check=True, capture_output=True, text=True).stdout.strip()
    subprocess.run(["xcrun", "simctl", "install", args.udid, str(args.app)], check=True)
    subprocess.run(["xcrun", "simctl", "privacy", args.udid, "grant", "microphone", args.bundle], check=True)
    wav, rules = args.out / "noise.wav", contract()
    samples = noise(wav)
    for turn, name in [(turn, name) for turn in range(1, args.repeat + 1) for name in args.case or CASES]:
        out = args.out / (name if turn == 1 else f"{name}-{turn}")
        out.mkdir()
        if name in JOINED:
            print(f"{name}: ok. {run_joined(args, out, rules, name)}", flush=True)
            continue
        scenario, flags = CASES[name]
        app = App(args, out, wav, ["-HMStandbyArm", "1", *flags])
        try:
            found = scenario(app, samples, rules)
            batches = app.of("batch")
            for batch in batches:
                check_batch(batch["body"], rules)
            print(f"{name}: ok. {found}. {len(batches)} batches inside the contract", flush=True)
        finally:
            app.close()


if __name__ == "__main__":
    main()
