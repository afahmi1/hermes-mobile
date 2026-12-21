#!/usr/bin/env python3
"""Voice drafts, joined: the real Debug app in the QA simulator against this tree's real bridge (Tests/
voice_draft_bridge.py, its own process per run), the real speech service, scripted speech and a scripted lean model.

Run from the repo under Bridge/hermes-python.sh's interpreter, TMPDIR in the scratch tree, the simulator idle:
    "$PY" Tests/VoiceDraftProbe.py <out> --app <Hermes.app> --udid <udid> --bundle <id> [--case a ...] [--measure]
Each run gets a fresh scratch Hermes home with its own state.db and chat. Evidence per run: app.log (HMVoiceProbe lines),
bridge.log, events.jsonl, rows.json, the latency and voice diagnostics rows, result.json, screen.png.
Checks live in Tests/voice_draft_checks.py.
"""
import argparse
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time
from uuid import uuid4

TESTS = Path(__file__).resolve().parent
sys.path.insert(0, str(TESTS))
from VoicePlaybackProbe import require_idle, speech  # noqa: E402
import voice_draft_checks as checks  # noqa: E402

RESERVED = (8642, 9131, 9145)
SCRATCH = Path.home() / ".hermes/cache/scratch"
WORDS = "What time is it in Tokyo"
CASES = {
    "a": {"segments": [{"words": WORDS, "frames": 3}]},
    "b": {"segments": [{"words": WORDS, "frames": 3}, {"words": "", "frames": 1},
                       {"words": "and in London", "frames": 2}]},
    "c": {"segments": [{"words": WORDS, "frames": 3}], "final": "What time is it in Kyoto"},
    "d": {"segments": [{"words": "Can you remind me to call mom at noon", "frames": 4}]},
    "e": {"segments": [{"words": WORDS, "frames": 3}], "lane": "shadow"},
    "f": {"segments": [{"words": WORDS, "frames": 3}], "args": ["-hm.voice.talkMode", "holdToTalk"]},
}


def free_port():
    while True:
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        if port not in RESERVED:
            return port


def start_bridge(run, sid, lane, first_ms, speech_url):
    for sub in ("home/.hermes", "state/markers", "tmp", "install-state"):
        (run / sub).mkdir(parents=True, exist_ok=True)
    env = {"PATH": "/usr/bin:/bin", "HOME": str(run / "home"), "HERMES_HOME": str(run / "home/.hermes"),
           "TMPDIR": str(run / "tmp"), "HERMES_MOBILE_STATE_DIR": str(run / "state"),
           "HM_PHONE_TURNS_DIR": str(run / "state/markers"), "HM_PROBE_SCRATCH": str(SCRATCH),
           "HERMES_INSTALL_STATE_DIR": str(run / "install-state"), "HERMES_DISABLE_LAZY_INSTALLS": "1",
           "PYTHONDONTWRITEBYTECODE": "1", "HERMES_API_PORT": str(free_port()), "PVOICE_URL": speech_url,
           "XDG_STATE_HOME": str(run / "home/.local/state"), "XDG_CONFIG_HOME": str(run / "home/.config"),
           "XDG_CACHE_HOME": str(run / "home/.cache"), "HERMES_GATEWAY_LOCK_DIR": str(run / "tmp"),
           "HERMES_MOBILE_VOICE_LANE": lane, "HERMES_MOBILE_VOICE_LANE_PROVIDER": "probe",
           "HERMES_MOBILE_VOICE_LANE_MODEL": "scripted-lane", "HERMES_MOBILE_VOICE_LANE_RECORD": "1",
           "HERMES_MOBILE_TEST_LANE_MODEL": "first_ms=%d,gap_ms=40" % first_ms, "TZ": "UTC", "LANG": "en_US.UTF-8"}
    log = (run / "bridge.log").open("w")
    proc = subprocess.Popen([sys.executable, "-B", str(TESTS / "voice_draft_bridge.py"), str(run), sid], env=env,
                            stdout=log, stderr=subprocess.STDOUT)
    ready = run / "bridge.ready.json"
    for _ in range(300):
        if ready.exists() or proc.poll() is not None:
            break
        time.sleep(.1)
    if not ready.exists():
        stop_bridge(proc)
        raise RuntimeError("Scratch bridge did not start; see %s" % (run / "bridge.log"))
    info = json.loads(ready.read_text())
    ready.unlink()  # the scratch token goes to the app's launch environment only
    if info["port"] in RESERVED:
        raise RuntimeError("Scratch bridge bound a reserved port")
    return proc, info


def stop_bridge(proc):
    if proc.poll() is None:
        proc.send_signal(signal.SIGTERM)
        try:
            proc.wait(timeout=20)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def launch_app(run, udid, bundle, info, sid, script, extra):
    require_idle()
    sim = ["xcrun", "simctl"]
    command = [*sim, "launch", "--terminate-running-process", "--console", udid, bundle, "-HMNoWhatsNew", "1",
               "-HMOpenChat", "default/" + sid, "-HMOpenChatAfter", "1200", "-HMVoiceProbeUtterance", "script",
               "-hm.dataConsent", "YES", "-hm.aiConsent.providers", '("?")', "-hm.voice.replyPace", "natural", *extra]
    env = dict(os.environ, SIMCTL_CHILD_HMServer="http://127.0.0.1:%d" % info["port"], SIMCTL_CHILD_HMToken=info["token"],
               SIMCTL_CHILD_HMVoiceProbeSpeech=json.dumps(script))
    log = run / "app.log"
    with log.open("w") as handle:
        proc = subprocess.Popen(command, env=env, stdout=handle, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 75
            while time.monotonic() < deadline and proc.poll() is None:
                if "HMVoice probe complete" in log.read_text(errors="replace"):
                    break
                time.sleep(.25)
            else:
                raise RuntimeError("App did not complete the run; see %s" % log)
            time.sleep(.5)
        finally:
            subprocess.run([*sim, "io", udid, "screenshot", str(run / "screen.png")], capture_output=True)
            subprocess.run([*sim, "terminate", udid, bundle], capture_output=True)
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.terminate()
                proc.wait(timeout=5)


def one_run(out, name, case, udid, bundle, speech_url, first_ms=600, drafts=True):
    run = out / name
    run.mkdir(parents=True)
    sid = "draft-probe-" + uuid4().hex[:12]
    script = {"segments": case["segments"], "tailMs": 14000, **({"final": case["final"]} if "final" in case else {})}
    extra = list(case.get("args", [])) + ([] if drafts else ["-HMVoiceDraft", "0"])
    proc, info = start_bridge(run, sid, case.get("lane", "on"), first_ms, speech_url)
    try:
        launch_app(run, udid, bundle, info, sid, script, extra)
    finally:
        stop_bridge(proc)
    evidence = checks.load(run)
    result = {"name": name, "sid": sid, "lane": case.get("lane", "on"), "first_ms": first_ms, "drafts": drafts,
              "bridge": {k: info[k] for k in ("lane", "drafts", "sink")}, **checks.timing(evidence)}
    (run / "result.json").write_text(json.dumps(result, indent=1))
    return evidence, result


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("out", type=Path)
    p.add_argument("--app", type=Path, required=True)
    p.add_argument("--udid", required=True)
    p.add_argument("--bundle", required=True)
    p.add_argument("--case", action="append", choices=sorted(CASES))
    p.add_argument("--measure", action="store_true", help="20 runs of (a): 600 and 2100 ms, drafts on and off")
    p.add_argument("--repeat", type=int, default=5)
    args = p.parse_args()
    out = args.out.resolve()
    if not out.is_relative_to(SCRATCH) or not Path(tempfile.gettempdir()).resolve().is_relative_to(SCRATCH):
        p.error("out and TMPDIR must be inside %s" % SCRATCH)
    out.mkdir(parents=True)
    require_idle()
    subprocess.run(["xcrun", "simctl", "install", args.udid, str(args.app)], check=True)
    subprocess.run(["xcrun", "simctl", "privacy", args.udid, "grant", "microphone", args.bundle], check=True)
    summary = {}
    with speech(out) as url:
        for key in args.case or ([] if args.measure else sorted(CASES)):
            evidence, result = one_run(out, "case-" + key, CASES[key], args.udid, args.bundle, url)
            result["checks"] = checks.CHECKS[key](evidence)
            result["pass"] = all(ok for ok, _ in result["checks"].values())
            (out / ("case-" + key) / "result.json").write_text(json.dumps(result, indent=1))
            summary["case-" + key] = result
            print(key, "PASS" if result["pass"] else "FAIL",
                  {n: ok for n, (ok, _) in result["checks"].items() if not ok}, flush=True)
        if args.measure:
            for first_ms in (600, 2100):
                for drafts in (True, False):
                    for i in range(args.repeat):
                        name = "m%d-%s-%d" % (first_ms, "on" if drafts else "off", i + 1)
                        _, result = one_run(out, name, CASES["a"], args.udid, args.bundle, url, first_ms, drafts)
                        summary[name] = result
                        print(name, {k: result.get(k) for k in checks.TIMING_KEYS}, flush=True)
    (out / "summary.json").write_text(json.dumps(summary, indent=1))
    if args.measure:
        print(checks.table(summary))


if __name__ == "__main__":
    main()
