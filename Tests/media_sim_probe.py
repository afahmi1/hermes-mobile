"""Reply media on the simulator from a scratch bridge: does each file a reply hands over play in the chat?

This checkout's bridge handler runs in-process on a free loopback port with scratch state, a scratch Hermes home
and a fake gateway (nothing reaches the live bridge on 9131, ~/.hermes/mobile or the live gateway). One chat holds
assistant replies that hand over each file with a MEDIA: line. The Debug UI-test app (not demo mode) signs in with
HMServer/HMToken and HMUIMediaTests taps each player. The report names, per file: the timeline row's kind and type,
the bridge's media requests, the poster and AVPlayerItem status and error from the app's Debug log, the clock, and
the screenshots (taken with `xcrun simctl io <udid> screenshot`). The files are only read, never changed.

    export TMPDIR=$HOME/.hermes/cache/scratch/voice-app-tmp
    source Bridge/hermes-python.sh; hermes_python
    "$PY" Tests/media_sim_probe.py "$TMPDIR/media-probe-1" --udid <udid> <file> [<file> ...]

Exit 0 when every file's item reached readyToPlay and its clock advanced, 1 otherwise, 2 for a setup failure.
"""
import argparse
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from uuid import uuid4

REPO = Path(__file__).resolve().parents[1]
SCRATCH = Path.home() / ".hermes/cache/scratch"


def require_idle():
    probe = subprocess.run(["pgrep", "-fl", "xcodebuild test|HMUITests-Runner"], capture_output=True, text=True)
    if probe.returncode != 1:
        raise SystemExit("Simulator is busy:\n" + probe.stdout)


def dead_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def shooter(udid, shots, stop):
    """Answer each `<step>.ready` from the UI test with a simctl screenshot named `<step>.png`."""
    while not stop.is_set():
        for ready in sorted(shots.glob("*.ready")):
            png = ready.with_suffix(".png")
            if not png.exists():
                tmp = shots / (ready.stem + ".tmp.png")
                subprocess.run(["xcrun", "simctl", "io", udid, "screenshot", str(tmp)], capture_output=True)
                if tmp.exists():
                    tmp.rename(png)
        time.sleep(0.2)


def write_chat(home, sid, files):
    from contextlib import closing
    from hermes_state import SessionDB
    with closing(SessionDB(home / "state.db")) as db:
        db.create_session(sid, source="cli")
        db.append_message(sid, "user", "Send me the clips and the voice sample.")
        for path in files:
            db.append_message(sid, "assistant", "Here is %s.\n\nMEDIA:%s" % (path.name, path))


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("out", type=Path)
    p.add_argument("--udid", required=True)
    p.add_argument("files", nargs="+", type=Path)
    args = p.parse_args()
    out = args.out.resolve()
    if not out.is_relative_to(SCRATCH.resolve()) or not Path(tempfile.gettempdir()).resolve().is_relative_to(SCRATCH.resolve()):
        p.error("out and TMPDIR must be under ~/.hermes/cache/scratch")
    files = [f.expanduser().resolve() for f in args.files]
    missing = [str(f) for f in files if not f.is_file()]
    if missing:
        p.error("missing: " + ", ".join(missing))
    out.mkdir(parents=True)
    shots = out / "shots"
    shots.mkdir()
    os.environ.update(HERMES_MOBILE_STATE_DIR=str(out / "state"), HM_PHONE_TURNS_DIR=str(out / "markers"),
                      HERMES_API_PORT=str(dead_port()))
    require_idle()
    sys.path.insert(0, str(REPO / "Tests"))
    from unittest.mock import AsyncMock, patch
    from test_voice_turns import VoiceTurns

    harness = VoiceTurns()
    harness.setUp()
    bridge = harness.bridge
    transcript = bridge.transcript
    requests = []
    original = bridge.H._send_ranged

    def logged(handler, path, ctype):
        requests.append({"t": round(time.time(), 2), "digest": handler.path.rsplit("/", 1)[-1][:12],
                         "file": Path(path).name, "range": handler.headers.get("Range"), "type": ctype,
                         "method": handler.command})
        return original(handler, path, ctype)

    harness.enterContext(patch.object(bridge.H, "_send_ranged", logged))
    harness.enterContext(patch.object(bridge, "UPSTREAM", ("127.0.0.1", int(os.environ["HERMES_API_PORT"]))))
    harness.enterContext(patch.object(harness.turns, "session_activity", AsyncMock(
        return_value={"epoch": "epoch", "events": [], "latest_seq": 0})))
    harness.enterContext(patch.object(bridge, "_SCHEDULE", None))
    home = Path(bridge.HERMES)
    (home / ".env").write_text("API_SERVER_KEY=%s\n" % uuid4().hex)
    sid = "media-probe-" + uuid4().hex[:12]
    write_chat(home, sid, files)
    host, port = harness.server.server_address[:2]
    if port in (9131, 9145) or Path(bridge.STATE_DIR).resolve() == (Path.home() / ".hermes/mobile").resolve():
        raise SystemExit("refusing: scratch bridge collided with live settings")
    names = {transcript._digest(f)[:12]: f.name for f in files}

    # Stage 1, the row: what the timeline route says each file is.
    conn_status, rows = timeline(host, port, harness.tokens["phone"], sid)
    refs = [m for row in rows for m in row.get("media") or []]
    report = {"chat": sid, "bridge": "http://%s:%d" % (host, port), "timeline_status": conn_status,
              "rows": [{k: m.get(k) for k in ("name", "kind", "mime", "size")} for m in refs], "files": {}}

    stop = threading.Event()
    shot_thread = threading.Thread(target=shooter, args=(args.udid, shots, stop), daemon=True)
    shot_thread.start()
    media_log = open(out / "app-media.log", "w")
    errors_log = open(out / "app-errors.log", "w")
    streams = [subprocess.Popen(["xcrun", "simctl", "spawn", args.udid, "log", "stream", "--style", "compact",
                                 "--level", "debug", "--predicate", 'subsystem == "local.hermes.media"'],
                                stdout=media_log, stderr=subprocess.STDOUT),
               subprocess.Popen(["xcrun", "simctl", "spawn", args.udid, "log", "stream", "--style", "compact",
                                 "--predicate", 'process == "Hermes" AND (messageType == error OR messageType == fault)'],
                                stdout=errors_log, stderr=subprocess.STDOUT)]
    env = dict(os.environ, TEST_RUNNER_HM_MEDIA_SERVER="http://%s:%d" % (host, port),
               TEST_RUNNER_HM_MEDIA_TOKEN=harness.tokens["phone"], TEST_RUNNER_HM_MEDIA_CHAT=sid,
               TEST_RUNNER_HM_MEDIA_SHOTS=str(shots), TEST_RUNNER_HM_MEDIA_NAMES=",".join(f.name for f in files))
    try:
        time.sleep(2)
        with open(out / "ui.log", "w") as ui:
            code = subprocess.run(["bash", "Tests/UI/run-ui.sh", args.udid,
                                   "-only-testing:HMUITests/HMUIMediaTests/testScratchBridgeRepliesPlay"],
                                  cwd=REPO, env=env, stdout=ui, stderr=subprocess.STDOUT).returncode
        time.sleep(2)
    finally:
        stop.set()
        for s in streams:
            s.terminate()
            s.wait(5)
        media_log.close()
        errors_log.close()
        shot_thread.join(5)
        if not harness.doCleanups():
            print("warning: scratch bridge cleanup reported a failure", file=sys.stderr)
    report["ui_exit"] = code
    report["ui_summary"] = [line for line in (out / "ui.log").read_text(errors="replace").splitlines()
                            if re.search(r"Executed \d+ test|\*\* TEST|error:|XCTAssert|skipped", line)][-8:]
    lines = (out / "app-media.log").read_text(errors="replace").splitlines()
    ok = True
    for tag, name in names.items():
        mine = [l.split("HMMedia ", 1)[1] for l in lines if "HMMedia " in l and (tag in l or " %s " % name in l)]
        clocks = [float(m.group(1)) for l in mine for m in [re.search(r" t=([0-9.]+) ", l)] if m]
        items = [l for l in mine if " item " in l]
        played = any("item readyToPlay" in l for l in items) and bool(clocks) and max(clocks) > 0.5
        ok &= played
        report["files"][name] = {"requests": [r for r in requests if r["file"] == name],
                                 "log": mine[:14], "max_clock": max(clocks) if clocks else None, "played": played}
    report["shots"] = sorted(str(s) for s in shots.glob("*.png") if not s.name.endswith(".tmp.png"))
    ui_notes = shots / "ui-notes.json"
    report["ui_notes"] = json.loads(ui_notes.read_text()) if ui_notes.exists() else None
    (out / "report.json").write_text(json.dumps(report, indent=2))
    print(json.dumps(report, indent=2))
    print("\nVERDICT:", "every file played" if ok and code == 0 else "NOT every file played (ui exit %d)" % code)
    return 0 if ok and code == 0 else 1


def timeline(host, port, token, sid):
    import http.client
    c = http.client.HTTPConnection(host, port, timeout=20)
    c.request("GET", "/m/p/default/api/sessions/%s/messages" % sid,
              headers={"Authorization": "Bearer " + token, "X-Hermes-Transcript": "timeline-v1"})
    r = c.getresponse()
    body = r.read()
    c.close()
    try:
        data = json.loads(body)
    except ValueError:
        return r.status, []
    return r.status, data.get("data") or data.get("messages") or []


if __name__ == "__main__":
    sys.exit(main())
