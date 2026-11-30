"""End-to-end acceptance for universal media, driven exactly the way the phone does it.

Starts THIS checkout's bridge on a spare port with its own state folder, against the live Hermes gateway (nothing
deployed, the running bridge untouched), then for each model:
  1. resumable upload of the recording (POST /m/uploads, PATCH chunks with Upload-Offset), which starts the digest;
  2. a new chat and a durable send naming the upload and the model (POST .../send with submission_id);
  3. the turn's events (GET /m/turns/<id>/events): the "Preparing video: ..." status labels the phone shows, then
     the reply text.
It reports each answer and whether it names what happens at the asked time and the URL on screen.

    "$PY" Tests/media_e2e.py <video> --question "what happens at 4:20 and what URL is on screen?" \\
        --expect deploy --expect "atlas-demo.dev/releases/v4-20?build=7731" \\
        --model claude-subscription-directsdk-experimental:claude-opus-5-5 --model deepseek:deepseek-chat

Chats it creates are titled "[universal media acceptance] ..." so they are easy to find and delete.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

BRIDGE = Path(__file__).resolve().parent.parent / "Bridge"


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Bridge:
    def __init__(self, state, port, python):
        self.state, self.port, self.python = Path(state), port, python
        self.env = dict(os.environ, HERMES_MOBILE_STATE_DIR=str(self.state), HERMES_MOBILE_PORT=str(port),
                        HERMES_MOBILE_AUTO_KEYS="0", HERMES_MOBILE_AUTOPROJECTS="0", PYTHONUNBUFFERED="1")
        self.proc = None
        self.token = None

    def start(self, log):
        self.state.mkdir(parents=True, exist_ok=True)
        self.proc = subprocess.Popen([self.python, str(BRIDGE / "hermes_mobile_bridge.py")], cwd=str(BRIDGE),
                                     env=self.env, stdout=open(log, "a"), stderr=subprocess.STDOUT)
        for _ in range(120):
            try:
                urllib.request.urlopen("http://127.0.0.1:%d/m/ping" % self.port, timeout=1)
                break
            except urllib.error.HTTPError:
                break
            except Exception:
                time.sleep(0.5)
        out = subprocess.run([self.python, str(BRIDGE / "hermes_mobile_bridge.py"), "--issue-token", "media-e2e",
                              "--owner"], cwd=str(BRIDGE), env=self.env, capture_output=True, text=True, timeout=60)
        self.token = out.stdout.strip().splitlines()[-1]

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                self.proc.kill()

    def call(self, method, path, body=None, headers=None, raw=None, timeout=120):
        data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
        req = urllib.request.Request("http://127.0.0.1:%d%s" % (self.port, path), data=data, method=method)
        req.add_header("Authorization", "Bearer " + self.token)
        if raw is None:
            req.add_header("Content-Type", "application/json")
        for k, v in (headers or {}).items():
            req.add_header(k, v)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return r.status, json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read() or b"{}")

    def upload(self, path, mime, chunk=8 * 1024 * 1024):
        data = Path(path).read_bytes()
        uid = uuid.uuid4().hex
        status, body = self.call("POST", "/m/uploads", {"upload_id": uid, "filename": Path(path).name, "mime": mime,
                                                         "size": len(data), "sha256": hashlib.sha256(data).hexdigest()})
        assert status == 200, body
        offset = body["offset"]
        while offset < len(data):
            status, body = self.call("PATCH", "/m/uploads/" + uid, raw=data[offset:offset + chunk],
                                     headers={"Upload-Offset": str(offset), "Content-Type": "application/octet-stream"})
            assert status == 200, body
            offset = body["offset"]
        return uid, hashlib.sha256(data).hexdigest()

    def events(self, turn_id, timeout=1800):
        """Yield the turn's events until it ends."""
        after, deadline = -1, time.time() + timeout
        while time.time() < deadline:
            req = urllib.request.Request("http://127.0.0.1:%d/m/turns/%s/events?after=%d" % (self.port, turn_id, after))
            req.add_header("Authorization", "Bearer " + self.token)
            req.add_header("Accept", "text/event-stream")
            try:
                with urllib.request.urlopen(req, timeout=60) as r:
                    for line in r:
                        line = line.decode(errors="replace").strip()
                        if not line.startswith("data:"):
                            continue
                        ev = json.loads(line[5:].strip())
                        after = max(after, int(ev.get("seq", after)))
                        yield ev
                        if ev.get("event") in ("run.completed", "run.failed", "run.cancelled"):
                            return
            except (urllib.error.URLError, TimeoutError, ConnectionError):
                time.sleep(1)


def run(bridge, video, mime, question, model, provider, bot):
    started = time.time()
    uid, sha = bridge.upload(video, mime)
    uploaded = time.time()
    # A title per file and run: Hermes reuses a chat with the same title, which would carry over context.
    request = {"title": "[universal media acceptance] %s %s %s" % (Path(video).name, model, uuid.uuid4().hex[:6]),
               "request_id": uuid.uuid4().hex}
    for attempt in range(24):  # like the phone, ride out a gateway that is reloading (up to 6 minutes)
        status, chat = bridge.call("POST", "/m/chat/%s/new" % bot, request)
        if status == 201 or status < 500:
            break
        time.sleep(5)
    assert status == 201, chat
    sid = chat["session_id"]
    send = {"text": question, "submission_id": str(uuid.uuid4()),
            "attachments": [{"filename": Path(video).name, "mime": mime, "upload_id": uid}]}
    if model:
        send["model"] = model
    if provider:
        send["provider"] = provider
    status, turn = bridge.call("POST", "/m/chat/%s/%s/send-once" % (bot, sid), send, timeout=300)
    assert status == 202, turn
    labels, reply, error, tools = [], "", None, []
    for ev in bridge.events(turn["turn_id"]):
        kind = ev.get("event")
        if kind == "status" and ev.get("text", "").startswith(("Preparing", "Prepared")):
            labels.append((round(time.time() - started, 1), ev["text"]))
        elif kind == "message.delta":
            reply += ev.get("delta") or ev.get("text") or ""
        elif kind == "tool.started":
            tools.append(ev.get("tool_name"))
        elif kind == "run.completed":
            reply = ev.get("output") or reply
        elif kind == "run.failed":
            error = ev.get("error")
    return {"model": model, "provider": provider, "session_id": sid, "sha256": sha,
            "upload_seconds": round(uploaded - started, 1), "total_seconds": round(time.time() - started, 1),
            "labels": labels, "tools": tools, "reply": reply.strip(), "error": error}


def main():
    p = argparse.ArgumentParser()
    p.add_argument("video")
    p.add_argument("--question", default="What happens at 4:20 in this recording, and what URL is on screen then?")
    p.add_argument("--expect", action="append", default=[])
    p.add_argument("--model", action="append", default=[], help="provider:model, or just model")
    p.add_argument("--bot", default="default")
    p.add_argument("--mime", default="video/mp4")
    p.add_argument("--state", default=None)
    p.add_argument("--out", default=None)
    a = p.parse_args()
    sys.path.insert(0, str(BRIDGE))
    state = a.state or tempfile.mkdtemp(prefix="media-e2e-")
    bridge = Bridge(state, free_port(), sys.executable)
    bridge.start(Path(state) / "bridge.log")
    results = []
    try:
        for spec in a.model or [""]:
            provider, _, model = spec.rpartition(":")
            result = run(bridge, a.video, a.mime, a.question, model or None, provider or None, a.bot)
            text = result["reply"].lower()
            result["found"] = {e: e.lower() in text for e in a.expect}
            results.append(result)
            print(json.dumps(result, indent=1), flush=True)
    finally:
        bridge.stop()
    if a.out:
        Path(a.out).write_text(json.dumps(results, indent=1))
    ok = all(r["found"] and all(r["found"].values()) and not r["error"] for r in results)
    print("ACCEPTANCE", "PASS" if ok else "FAIL", "state:", state)
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
