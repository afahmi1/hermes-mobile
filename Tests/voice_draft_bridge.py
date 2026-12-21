#!/usr/bin/env python3
"""A scratch bridge for Tests/VoiceDraftProbe.py, run as its own process: this tree's real bridge code (handler, voice
sessions, fast lane, drafts and the real recording sink on a scratch Hermes home with its own state.db), the bridge
tests' fake gateway (which also writes the agent's rows, as the gateway would), the real speech service the caller
started (PVOICE_URL), and a scripted lean model.

Test-only, and fenced three ways: it lives in Tests/, which Bridge/install.sh never copies (it rsyncs Bridge/ alone);
Bridge/ code never reads HERMES_MOBILE_TEST_LANE_MODEL (Tests/test_voice_probe_fence.py checks both); and it refuses to
start unless that variable is set and HOME, HERMES_HOME, the state dir, TMPDIR and the install state dir all sit under
HM_PROBE_SCRATCH. An audit hook then blocks writes and SQLite opens outside that root, connections off this machine,
and connections to the live bridge (9131), speech service (9145) and gateway (8642).

    HERMES_MOBILE_TEST_LANE_MODEL="first_ms=600,gap_ms=40"   delay to the first lean text, then between deltas
    python Tests/voice_draft_bridge.py <run dir> <chat id>

Writes <run>/bridge.ready.json (port, token: mode 0600) once serving, and <run>/events.jsonl: every request (arrival
and answer, epoch ms), draft open/cancel/take/use, each send's words and named draft, lean calls (start, first text,
end), sink records, gateway RPCs and every frame written to the phone's audio stream. SIGTERM stops it and writes
<run>/rows.json, the chat's stored rows."""
import json
import os
import signal
import struct
import sys
import threading
import time
from pathlib import Path

TESTS = Path(__file__).resolve().parent
TEST_MODEL_ENV = "HERMES_MOBILE_TEST_LANE_MODEL"
RESERVED_PORTS = frozenset({8642, 9131, 9145})
LOCAL = ("127.0.0.1", "::1", "localhost")
TASK_WORDS = ("remind", "schedule", "calendar", "email", "book a", "set a timer")
_LOG_LOCK = threading.Lock()
_LOG = None


def log(kind, **fields):
    with _LOG_LOCK:
        _LOG.write(json.dumps({"t": round(time.time() * 1000, 1), "kind": kind, **fields}, default=str) + "\n")
        _LOG.flush()


def guard(env):
    """The scratch root, or exit 2 before anything is imported or written."""
    scratch = env.get("HM_PROBE_SCRATCH", "")
    if not env.get(TEST_MODEL_ENV) or "/cache/scratch" not in scratch:
        sys.exit("voice_draft_bridge: needs %s and HM_PROBE_SCRATCH (a .../cache/scratch root)" % TEST_MODEL_ENV)
    root = Path(scratch).resolve()
    for key in ("HOME", "HERMES_HOME", "HERMES_MOBILE_STATE_DIR", "TMPDIR", "HERMES_INSTALL_STATE_DIR"):
        if not env.get(key) or not Path(env[key]).resolve().is_relative_to(root):
            sys.exit("voice_draft_bridge: %s must be inside %s" % (key, root))
    if env.get("HERMES_DISABLE_LAZY_INSTALLS") != "1":
        sys.exit("voice_draft_bridge: HERMES_DISABLE_LAZY_INSTALLS=1 is required before Hermes is imported")
    return root


def fence(root):
    allowed = (str(root), "/dev/null", "/dev/tty", "/dev/urandom", "/dev/random")
    write_flags = os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_APPEND | os.O_TRUNC

    def inside(path):
        if not isinstance(path, (str, bytes, os.PathLike)):
            return True
        text = os.path.abspath(os.fsdecode(path))
        return any(text == a or text.startswith(a.rstrip("/") + "/") for a in allowed)

    def hook(event, args):
        if event == "open" and len(args) >= 3:
            path, mode, flags = args[:3]
            writes = any(c in mode for c in "wax+") if isinstance(mode, str) else bool((flags or 0) & write_flags)
            if writes and not inside(path):
                raise PermissionError("probe fence: write outside scratch: %s" % (path,))
        elif event == "sqlite3.connect" and args:
            name = os.fsdecode(args[0]) if isinstance(args[0], (str, bytes, os.PathLike)) else ""
            name = name[5:].split("?", 1)[0] if name.startswith("file:") else name
            if name and name != ":memory:" and not inside(name):
                raise PermissionError("probe fence: SQLite outside scratch: %s" % name)
        elif event == "socket.connect" and len(args) > 1 and isinstance(args[1], tuple) and len(args[1]) >= 2:
            host, port = args[1][:2]
            if host not in LOCAL or port in RESERVED_PORTS:
                raise PermissionError("probe fence: connection to %s:%s" % (host, port))
    sys.addaudithook(hook)


def settings(text):
    values = dict(part.split("=", 1) for part in text.split(",") if "=" in part)
    return int(values.get("first_ms", 600)), int(values.get("gap_ms", 40))


def session_db(home, **kw):
    import warnings
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", DeprecationWarning)
        from hermes_state import SessionDB
    return SessionDB(Path(home) / "state.db", **kw)


def seed(home, sid):
    """The chat as the gateway leaves it: a session row and one earlier exchange. The scratch home also gets a
    placeholder API key, so the bridge serves the phone's transcript pages from this state.db (a request it cannot
    serve there goes to HERMES_API_PORT, which nothing listens on)."""
    (Path(home) / ".env").write_text("API_SERVER_KEY=scratch-probe-placeholder\n")
    db = session_db(home)
    try:
        db.create_session(sid, source="cli")
        db.append_message(sid, "user", "hello there")
        db.append_message(sid, "assistant", "Hi. What's up?")
    finally:
        db.close()


def stored_rows(home, sid):
    db = session_db(home, read_only=True)
    try:
        return [{"role": r["role"], "content": r["content"], "uid": r.get("message_uid"),
                 "meta": r.get("display_metadata")} for r in db.get_messages(sid)]
    finally:
        db.close()


def make_model(lane, first_ms, gap_ms):
    class ScriptedLaneModel(lane.LaneModel):
        """Answers after `first_ms`: the sentinel for a task, otherwise two sentences that quote the words."""
        provider, model = "probe", "scripted-lane"

        def stream(self, system, messages, cancel):
            words = str(messages[-1]["content"])
            log("lean_call", words=words, first_ms=first_ms)
            task = any(w in words.lower() for w in TASK_WORDS)
            deltas = [lane.SENTINEL] if task else [
                "Scripted reply ", "to %s. " % words.strip().rstrip(".?!"), "That is all for now."]
            for i, delta in enumerate(deltas):
                if cancel.wait(first_ms / 1000 if i == 0 else gap_ms / 1000):
                    log("lean_cancelled", words=words, at_delta=i)
                    return
                if i == 0:
                    log("lean_first_text", words=words, text=delta)
                yield delta
            log("lean_end", words=words, reply="".join(deltas))

    model = ScriptedLaneModel()
    return lambda provider, name: model


def wrap(owner, name, describe):
    original = getattr(owner, name)

    def wrapped(*args, **kwargs):
        started = round(time.time() * 1000, 1)
        try:
            result = original(*args, **kwargs)
        except Exception as exc:
            log(name, started=started, error="%s: %s" % (type(exc).__name__, exc), **describe(args, None))
            raise
        log(name, started=started, **describe(args, result))
        return result
    setattr(owner, name, wrapped)


class Tap:
    """The phone's audio stream: each complete frame is logged as it is written (PCM by size only)."""

    def __init__(self, raw, session):
        self.raw, self.session = raw, session

    def write(self, data):
        if len(data) >= 5 and data[0] in (1, 2) and struct.unpack(">I", bytes(data[1:5]))[0] == len(data) - 5:
            if data[0] == 2:
                log("pcm", session=self.session, bytes=len(data) - 5)
            else:
                log("audio_event", session=self.session, event=json.loads(bytes(data[5:])))
        return self.raw.write(data)

    def __getattr__(self, name):
        return getattr(self.raw, name)


def main():
    global _LOG
    root = guard(os.environ)
    run, sid = Path(sys.argv[1]).resolve(), sys.argv[2]
    if not run.is_relative_to(root):
        sys.exit("voice_draft_bridge: the run dir must be inside the scratch root")
    fence(root)
    _LOG = (run / "events.jsonl").open("a")
    sys.path[:0] = [str(TESTS), str(TESTS.parent / "Bridge")]
    home = Path(os.environ["HERMES_HOME"])
    seed(home, sid)
    from http.server import ThreadingHTTPServer
    from unittest.mock import AsyncMock
    import hermes_mobile_bridge as bridge
    import bridge_lane as lane
    import bridge_lane_drafts as drafts
    import bridge_voice as voice
    from test_voice_turns import Gateway, complete, gateway_event

    class ProbeGateway(Gateway):
        async def rpc(self, client, method, **params):
            log("gateway", method=method, text=params.get("text"), voice_turn=params.get("voice_turn"))
            if method == "prompt.submit":
                words = str(params.get("text") or "")
                reply = "Agent reply to: %s." % words.strip().splitlines()[-1].rstrip(".?!") if words.strip() else "Agent."
                self.events = [gateway_event("message.delta", text=reply), complete()]
                db = session_db(home)  # the gateway stores the agent turn's rows
                try:
                    db.append_message(sid, "user", words)
                    db.append_message(sid, "assistant", reply)
                finally:
                    db.close()
            return await super().rpc(client, method, **params)

    turns, gateway = bridge.turns, ProbeGateway()
    for key, value in {"connect": gateway.connect, "_rpc": gateway.rpc, "EVENT_HOOK": None, "ACTIVITY_HOOK": None,
                       "_ledger_for": lambda *_: {}, "_cost_after": AsyncMock(return_value=None),
                       "_recover_gap": AsyncMock(return_value=False)}.items():
        setattr(turns, key, value)
    bridge.prepare_workspace_turn = lambda *a, **k: None
    bridge.admissions_dir = lambda *a, **k: bridge.STATE_DIR / "admissions"
    lane.MODEL_FACTORY = make_model(lane, *settings(os.environ[TEST_MODEL_ENV]))
    wrap(drafts.STORE, "open", lambda a, r: {"draft": a[2].get("draft_id"), "words": a[2].get("text"), "result": r})
    wrap(drafts.STORE, "cancel", lambda a, r: {"draft": a[2], "dropped": r})
    wrap(drafts.STORE, "take", lambda a, r: {"named": a[3], "found": getattr(r, "id", None)})
    wrap(drafts, "use", lambda a, r: {"draft": a[0].id, "decision": a[0].decision(), "used": r})
    wrap(lane, "begin", lambda a, r: {"turn": a[0].id, "words": a[0].text, "voice": getattr(a[0], "voice_draft", None)})
    wrap(lane.SINK, "record", lambda a, r: {"submission": a[1], "user": a[2], "reply": a[3], "ok": r})
    write_stream = voice._write_stream
    voice._write_stream = lambda handler, session, reader: (
        setattr(handler, "wfile", Tap(handler.wfile, session.id)), write_stream(handler, session, reader))[1]

    class Handler(bridge.H):
        def parse_request(self):
            self.arrived = round(time.time() * 1000, 1)
            return super().parse_request()

        def log_request(self, code="-", size="-"):
            log("http", method=self.command, path=self.path, code=code, arrived=getattr(self, "arrived", None))
            super().log_request(code, size)

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    if port in RESERVED_PORTS:
        sys.exit("voice_draft_bridge: bound a reserved port")
    ready = run / "bridge.ready.json"
    tmp = run / ".ready.tmp"
    tmp.write_text(json.dumps({"port": port, "pid": os.getpid(), "sid": sid, "token": bridge.make_token("draft-probe"),
                               "lane": lane.settings().mode, "drafts": drafts.enabled(),
                               "sink": type(lane.SINK).__name__}))
    tmp.chmod(0o600)
    tmp.rename(ready)
    log("ready", port=port, lane=lane.settings().mode, drafts=drafts.enabled(), sink=type(lane.SINK).__name__)
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    signal.signal(signal.SIGINT, lambda *_: stop.set())
    threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
    stop.wait()
    server.shutdown()
    server.server_close()
    drafts.STORE.clear()
    with voice.SESSIONS.lock:
        live = list(voice.SESSIONS.live.values())
    for session in live:
        voice.SESSIONS.close(session)
    (run / "rows.json").write_text(json.dumps(stored_rows(home, sid), indent=1))
    log("stopped")


if __name__ == "__main__":
    main()
