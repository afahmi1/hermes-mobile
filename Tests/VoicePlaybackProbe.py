#!/usr/bin/env python3
"""Debug simulator playback probe: real HTTP bridge and real speech, with a fake chat gateway.

Run from the repo under Bridge/hermes-python.sh's interpreter; see docs/voice/app.md.
The wire WAV is written from the bytes the handler flushes to the app, not a second synthesis.
"""
import argparse
import contextlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import socket
import struct
import subprocess
import time
from urllib.request import Request, urlopen
from uuid import uuid4
import wave


def free_port():
    while True:
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        if port not in (9131, 9145):
            return port


def speak(url, text):
    req = Request(url + "/v1/speak", data=json.dumps({"text": text, "rate": 24000}).encode(),
                  headers={"Content-Type": "application/json"})
    with urlopen(req, timeout=60) as response:
        return response.read()


def write_wave(path, data):
    with wave.open(str(path), "wb") as wav:
        wav.setparams((1, 2, 24000, 0, "NONE", "not compressed"))
        wav.writeframes(data)


@contextlib.contextmanager
def speech(out):
    repo = Path(os.environ.get("PVOICE_REPO", Path.home() / "PrometheusVoice"))
    env = dict(os.environ, PVOICE_PORT=str(free_port()), PVOICE_DATA=str(out / "speech"), PVOICE_KEEP_AUDIO="0")
    url = "http://127.0.0.1:" + env["PVOICE_PORT"]
    with (out / "speech.log").open("w") as log:
        proc = subprocess.Popen([str(repo / ".venv/bin/python"), "-m", "pvoice.server"], cwd=repo,
                                env=env, stdout=log, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 120
            while time.monotonic() < deadline and proc.poll() is None:
                try:
                    with urlopen(url + "/health", timeout=2) as response:
                        if json.load(response)["model_loaded"]:
                            break
                except OSError:
                    pass
                time.sleep(.5)
            else:
                raise RuntimeError("Scratch speech failed to load; see speech.log")
            speak(url, "Warm up.")
            yield url
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()


class Wire:
    def __init__(self, dest, burst):
        self.dest, self.burst = dest, burst
        self.pcm, self.events, self.frames = bytearray(), [], []
        self.split, self.stalled = 320 * 48, False
        self.piece = 0
        self.output: io.BufferedIOBase

    def wrap(self, write_stream):
        def wrapped(handler, session, reader):
            output = handler.wfile
            handler.wfile = self
            self.output = output
            try:
                write_stream(handler, session, reader)
            finally:
                handler.wfile = output
                write_wave(self.dest / "wire.wav", self.pcm)
                (self.dest / "wire.json").write_text(json.dumps({"events": self.events, "pcm": self.frames}, indent=2))
        return wrapped

    def flush(self):
        self.output.flush()

    def write(self, data):
        # HTTP headers are written once, then complete bridge wire frames.
        if len(data) < 5 or data[0] not in (1, 2) or struct.unpack(">I", data[1:5])[0] != len(data) - 5:
            return self.output.write(data)
        payload = data[5:]
        if data[0] == 1:
            event = json.loads(payload)
            self.events.append(dict(event, offset=len(self.pcm) // 2, time=time.monotonic()))
            if event["type"] == "sentence_start":
                self.piece = len(self.pcm)
                self.stalled = False
            return self.output.write(data)
        count = len(payload)
        remaining = self.split - (len(self.pcm) - self.piece)
        if self.burst and not self.stalled and count > remaining:
            if remaining:
                self.write_pcm(payload[:remaining])
            self.stalled = True
            self.flush()
            # Include time the real synthesizer spent making the next packet, so the gap *on the wire* is 400 ms.
            time.sleep(max(0, self.frames[-1]["time"] + .400 - time.monotonic()))
            payload = payload[remaining:]
        self.write_pcm(payload)
        return count + 5

    def write_pcm(self, pcm):
        offset = len(self.pcm) // 2
        self.output.write(struct.pack(">BI", 2, len(pcm)) + pcm)
        self.frames.append({"offset": offset, "samples": len(pcm) // 2, "time": time.monotonic()})
        self.pcm.extend(pcm)


def require_idle():
    probe = subprocess.run(["pgrep", "-fl", "xcodebuild test|HMUITests-Runner"], capture_output=True)
    if probe.returncode != 1:
        raise RuntimeError("Simulator is busy or could not check for another test runner")


def run_case(out, udid, bundle, scenario, url, launch_args):
    from unittest.mock import AsyncMock, patch
    from test_voice_turns import VoiceTurns, complete, gateway_event, voice

    require_idle()
    out.mkdir()
    wire = Wire(out, scenario == "bursty")
    bridge = VoiceTurns()
    sim = ["xcrun", "simctl"]
    def call(*args, **kw):
        return subprocess.run([*sim, *args], check=True, capture_output=True, text=True, **kw).stdout.strip()
    chat = "voice-probe-" + uuid4().hex
    try:
        bridge.setUp()
        bridge.gateway.events = [gateway_event("message.delta", text=REPLY), complete()]
        bridge.enterContext(patch.object(bridge.turns, "session_activity", AsyncMock(
            return_value={"epoch": "epoch", "events": [], "latest_seq": 0})))
        bridge.enterContext(patch.object(bridge.bridge, "_SCHEDULE", None))
        bridge.enterContext(patch.dict(os.environ, PVOICE_URL=url))
        bridge.enterContext(patch.object(voice, "_write_stream", wire.wrap(voice._write_stream)))
        assert bridge.has_voice(), "Scratch bridge did not advertise voice_v1"
        host, port = bridge.server.server_address[:2]
        if port in (9131, 9145):
            raise RuntimeError("Scratch bridge unexpectedly bound a reserved port")
        launch_env = dict(os.environ, SIMCTL_CHILD_HMServer=f"http://{host}:{port}",
                          SIMCTL_CHILD_HMToken=bridge.tokens["phone"])
        container = Path(call("get_app_container", udid, bundle, "data"))
        call("privacy", udid, "grant", "microphone", bundle)
        wav = container / "tmp/voice-mixer-probe.wav"
        previous = wav.stat().st_mtime_ns if wav.exists() else 0
        command = [*sim, "launch", "--terminate-running-process", "--console", udid, bundle,
                   "-HMNoWhatsNew", "1", "-HMOpenChat", "default/" + chat, "-HMOpenChatAfter", "1200",
                   "-HMVoiceProbeUtterance", "Check scratch playback.", "-HMVoiceProbeMixer", "1",
                   "-HMVoiceProbeScenario", scenario, "-hm.dataConsent", "YES",
                   "-hm.aiConsent.providers", '("?")', *launch_args]
        if scenario == "borrowed":
            command += ["-HMStandbyProbeHold", "1"]
        log = out / "app.log"
        with log.open("w") as handle:
            proc = subprocess.Popen(command, env=launch_env, stdout=handle, stderr=subprocess.STDOUT)
            try:
                deadline = time.monotonic() + 30
                while time.monotonic() < deadline and proc.poll() is None:
                    if "HMVoice probe complete" in log.read_text(errors="replace"):
                        break
                    time.sleep(.2)
                else:
                    subprocess.run([*sim, "io", udid, "screenshot", str(out / "failure.png")], capture_output=True)
                    raise RuntimeError(f"App did not complete the probe; see {log}")
                console = log.read_text(errors="replace")
                if "HMVoice probe mixer " in console:
                    raise RuntimeError(f"Mixer recorder reported an incomplete capture; see {log}")
                if not wav.exists() or wav.stat().st_mtime_ns == previous:
                    raise RuntimeError("App did not write a fresh mixer WAV")
                shutil.copyfile(wav, out / "mixer.wav")
                for _ in range(25):
                    if (out / "wire.json").exists():
                        break
                    time.sleep(.1)
                assert wire.pcm and any(event["type"] == "turn_end" for event in wire.events)
                if scenario == "borrowed":
                    callbacks = [int(frames) for frames in re.findall(r"HMVoice played-back callback samples=(\d+)", console)]
                    assert callbacks and sum(callbacks) == len(wire.pcm) // 2, (callbacks, len(wire.pcm) // 2)
                    match = re.search(r"HMStandby probe after stop buffersBefore=(\d+) buffersAfter=(\d+) "
                                      r"recipePreserved=true engineRunning=true", console)
                    assert match, f"The base recipe or engine did not survive the borrower; see {log}"
                    before, after = map(int, match.groups())
                    assert 0 < before < after, (before, after)
                    print(f"borrowed: {len(callbacks)} played-back callbacks ({sum(callbacks)} frames), "
                          f"base recipe unchanged and live tap advanced {before} -> {after} after stop", flush=True)
                diag = bridge.bridge.STATE_DIR / "diagnostics/voice.jsonl"
                for _ in range(15):
                    if diag.exists() and diag.stat().st_size:
                        shutil.copyfile(diag, out / "voice.jsonl")
                        break
                    time.sleep(.1)
            finally:
                subprocess.run([*sim, "terminate", udid, bundle], capture_output=True)
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.terminate()
                    proc.wait(timeout=5)
    finally:
        if not bridge.doCleanups():
            raise RuntimeError("Scratch bridge cleanup failed")
    print(f"{scenario}: {len(wire.pcm) / 48:.1f} ms of delivered PCM; mixer WAV captured", flush=True)


REPLY = "Here is a quick voice check so you can hear how a reply sounds."


def main():
    import tempfile
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("out", type=Path)
    p.add_argument("--app", type=Path)
    p.add_argument("--udid")
    p.add_argument("--bundle")
    p.add_argument("--clip", type=Path, help="Generate the offline clip from the same real speech service instead")
    p.add_argument("--case", action="append", choices=("clean", "echo", "configuration", "bursty", "borrowed"))
    p.add_argument("--echo-off", action="store_true")
    p.add_argument("--headset-mic", action="store_true")
    args = p.parse_args()
    args.out = args.out.resolve()
    scratch = Path.home() / ".hermes/cache/scratch"
    temp = Path(tempfile.gettempdir()).resolve()
    roots = {path.resolve() for path in (scratch / "voice-app-tmp", *scratch.glob("standby-*/tmp"))}
    if temp not in roots or not args.out.is_relative_to(temp):
        p.error("out and TMPDIR must be isolated under the prescribed scratch directory")
    args.out.mkdir(parents=True)
    home = args.out / "hermes"
    home.mkdir()
    (args.out / "state").mkdir()
    os.environ.update(HERMES_HOME=str(home), HERMES_MOBILE_STATE_DIR=str(args.out / "state"),
                      HM_PHONE_TURNS_DIR=str(args.out / "markers"))
    if not args.clip:
        require_idle()
        subprocess.run(["xcrun", "simctl", "install", args.udid, str(args.app)], check=True)
    with speech(args.out) as url:
        if args.clip:
            pcm = speak(url, REPLY)
            assert 144000 <= len(pcm) <= 192000 and len(pcm) % 2 == 0, len(pcm)
            args.clip.write_bytes(pcm)
            print(f"{args.clip}: {len(pcm)} bytes, {len(pcm)/48000:.3f} s, 24000 Hz s16le")
        else:
            launch_args = []
            if args.echo_off:
                launch_args += ["-hm.voice.echoCancellation", "NO"]
            if args.headset_mic:
                launch_args += ["-hm.voice.headsetMicrophone", "YES"]
            for case in args.case or ("clean", "echo", "configuration", "bursty"):
                run_case(args.out / case, args.udid, args.bundle, case, url, launch_args)


if __name__ == "__main__":
    main()
