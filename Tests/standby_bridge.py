#!/usr/bin/env python3
"""The Mac's side of the `joined` case in Tests/StandbyProbe.py, run as its own process: this tree's real bridge (its HTTP
handler, voice sessions, turns, and the store and cleaner of the diagnostics) on a scratch Hermes home, with the bridge
tests' fake gateway and a voice that answers with the clips of Tests/standby_recording.py.

    python Tests/standby_bridge.py <run dir> <recording dir> [lose]

`lose`: the first question that is sent to it is never answered. The moment it is in, the whole process stops, as a Mac that
goes to sleep: it takes connections and answers nobody. Tests/standby_joined.py wakes it (SIGCONT). It then drops that request
and works again.

Fenced as Tests/voice_draft_bridge.py is, whose guard and fence it uses: scratch folders only, this machine only, and
never the live bridge, gateway or speech service. Writes <run>/bridge.ready.json (port and token, mode 0600) once it
serves, and <run>/events.jsonl: every request, every message as it arrived, and every frame of speech by its size.
"""
import json
import os
from pathlib import Path
import signal
import sys
import threading
import time
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parent))
import voice_draft_bridge as base  # noqa: E402

FRAME = 4_800  # 100 ms of 24 kHz s16le, about what the real voice sends at a time


def scripted_voice(clips):
    """The voice tests' stand-in for the speech service, speaking `clips` (sentence -> PCM) in frames of FRAME bytes."""
    import test_voice_fake_service as fake

    whole = fake.framed

    def framed(kind, payload):
        if kind != 2:
            return whole(kind, payload)
        return b"".join(whole(2, payload[at:at + FRAME]) for at in range(0, len(payload), FRAME))

    def speak(text):
        setattr(fake, "PCM", clips[text])  # sent right after the sentence is announced, by the thread that asks this
        return text

    setattr(fake, "framed", framed)
    voice = fake.FakeSpeech()
    voice.transform = speak
    return voice


def scripted_gateway(home, replies):
    from test_voice_turns import Gateway, complete, gateway_event

    class Chats(Gateway):
        """Makes chats, answers message n with reply n and keeps both in the chat, as Hermes does."""

        async def rpc(self, client, method, **params):
            base.log("gateway", method=method)
            if method == "session.create":
                sid = "standby-" + uuid4().hex[:12]
                db = base.session_db(home)
                try:
                    db.create_session(sid, source="gui")
                finally:
                    db.close()
                return {"session_id": sid, "stored_session_id": sid}
            if method != "prompt.submit":
                return await super().rpc(client, method, **params)
            turn = sum(1 for call, _ in self.calls if call == method) + 1
            reply, admission = " ".join(replies[turn - 1]), "admission-%d" % turn
            self.events = []
            for item in (gateway_event("message.delta", text=reply), complete()):
                item.update(admission_id=admission, payload={**item["payload"], "admission_id": admission})
                self.events.append(item)
            db = base.session_db(home)
            try:
                db.append_message(params["session_id"], "user", params["text"])
                db.append_message(params["session_id"], "assistant", reply)
            finally:
                db.close()
            return {**await super().rpc(client, method, **params), "admission_id": admission}

    return Chats()


def main():
    root = base.guard(os.environ)
    run, recording = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    if not run.is_relative_to(root):
        sys.exit("standby_bridge: the run dir must be inside the scratch root")
    base.fence(root)
    base._LOG = (run / "events.jsonl").open("a")
    sys.path[:0] = [str(base.TESTS), str(base.TESTS.parent / "Bridge")]
    home = Path(os.environ["HERMES_HOME"])
    # A placeholder, so that the bridge reads the chats from this home's own database.
    (home / ".env").write_text("API_SERVER_KEY=scratch-probe-placeholder\n")

    import wave
    replies = json.loads((recording / "marks.json").read_text())["replies"]
    clips = {}
    for sentence in (piece for reply in replies for piece in reply):
        with wave.open(str(recording / sentence["file"])) as clip:
            clips[sentence["text"]] = clip.readframes(clip.getnframes())

    from http.server import ThreadingHTTPServer
    from unittest.mock import AsyncMock
    with scripted_voice(clips) as voice_service:
        os.environ["PVOICE_URL"] = voice_service.url
        import hermes_mobile_bridge as bridge
        import bridge_voice as voice
        turns, gateway = bridge.turns, scripted_gateway(home, [[piece["text"] for piece in reply] for reply in replies])
        for key, value in {"connect": gateway.connect, "_rpc": gateway.rpc, "EVENT_HOOK": None, "ACTIVITY_HOOK": None,
                           "_ledger_for": lambda *_: {}, "_cost_after": AsyncMock(return_value=None),
                           "_recover_gap": AsyncMock(return_value=False)}.items():
            setattr(turns, key, value)
        bridge.prepare_workspace_turn = lambda *a, **k: None
        bridge.admissions_dir = lambda *a, **k: bridge.STATE_DIR / "admissions"
        write_stream = voice._write_stream
        voice._write_stream = lambda handler, session, reader: (
            setattr(handler, "wfile", base.Tap(handler.wfile, session.id)), write_stream(handler, session, reader))[1]

        to_lose, one_at_a_time = ["the first question"] if "lose" in sys.argv[3:] else [], threading.Lock()

        class Handler(bridge.H):
            def json_body(self):
                body = super().json_body()
                if self.path.endswith("/send-once"):
                    with one_at_a_time:
                        lost = bool(to_lose) and to_lose.pop()
                    base.log("lost" if lost else "message", text=body.get("text"), voice=(body.get("voice") or {}).get("session"),
                             chat=self.path.split("/")[-2], timing=body.get("voice"))
                    if lost:
                        os.kill(os.getpid(), signal.SIGSTOP)
                        time.sleep(0.05)  # the other threads stop a moment later than this one
                        base.log("awake")
                        self.close_connection = True
                        raise ConnectionAbortedError("the probe lost this one")
                return body

            def log_request(self, code="-", size="-"):
                base.log("http", method=self.command, path=self.path, code=code)
                super().log_request(code, size)

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        port = server.server_address[1]
        if port in base.RESERVED_PORTS:
            sys.exit("standby_bridge: bound a reserved port")
        made = run / ".ready.tmp"
        made.write_text(json.dumps({"port": port, "token": bridge.make_token("standby-probe")}))
        made.chmod(0o600)
        made.rename(run / "bridge.ready.json")
        stop = threading.Event()
        for name in (signal.SIGTERM, signal.SIGINT):
            signal.signal(name, lambda *_: stop.set())
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
        stop.wait()
        server.shutdown()
        server.server_close()
        with voice.SESSIONS.lock:
            live = list(voice.SESSIONS.live.values())
        for session in live:
            voice.SESSIONS.close(session)
        base.log("stopped", at=time.time())


if __name__ == "__main__":
    main()
