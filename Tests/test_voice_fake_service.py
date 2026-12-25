"""A loopback, chunked-HTTP stand-in for PrometheusVoice (no model or dependencies)."""
import _isolation  # noqa: F401
import json
import queue
import re
import select
import socket
import struct
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from uuid import uuid4


PCM = b"\x17\x00\x00\x00\xe9\xff"
_BOUNDARY = re.compile(r"(?<=[.!?])\s+")


def framed(kind, payload):
    return struct.pack(">BI", kind, len(payload)) + payload


def wire_event(kind, **data):
    return framed(1, json.dumps({"type": kind, **data}, ensure_ascii=False).encode())


class FakeSpeech:
    def __init__(self):
        self.loaded = True
        self.down = False
        self.truncate_audio = False
        self.truncate_at = None  # or only the piece with this index
        self.fail_text = False
        self.transform = lambda text: text
        self.gates = {}  # path action -> (entered, release); used for deterministic stalls
        self.calls = []
        self.sessions = {}
        self.deleted = []
        self.feedback = []
        self.warm_status = 200  # 404 plays an older service
        self.warm_delay = 0.0
        self.warm_body = {"ok": True, "skipped": False, "ms": 41.6}
        self.warm_release = threading.Event()
        # A cold model, as PrometheusVoice has one after days without work: `cold_s` seconds pass before its first
        # audio, whoever asks first (0 while one waits: ready now). One model call runs at a time; every other request
        # is answered at once meanwhile.
        self.cold_s = 0.0
        self.slot = threading.Lock()
        self.over = threading.Event()  # this stand-in is closing
        self._lock = threading.Lock()

    def generate(self, gone):
        """One model call. False: its caller hung up, which stops it as in the service, and the model is still cold."""
        while not self.slot.acquire(timeout=0.01):
            if gone():
                return False
        try:
            began = time.monotonic()
            while time.monotonic() < began + self.cold_s:
                if self.over.wait(0.01) or gone():
                    return False
            self.cold_s = 0.0
            return True
        finally:
            self.slot.release()

    def warm_count(self):
        with self._lock:
            return sum(1 for method, path, _ in self.calls if (method, path) == ("POST", "/v1/warm"))

    def stall(self, action):
        self.gates[action] = threading.Event(), threading.Event()
        return self.gates[action]

    def wait_on(self, action):
        gate = self.gates.get(action)
        if gate:
            entered, release = gate
            entered.set()
            release.wait(8)

    def __enter__(self):
        fake = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format, *args):
                pass

            def reply(self, status, body):
                payload = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(payload)
                self.close_connection = True

            def gone(self):
                return bool(select.select([self.connection], [], [], 0)[0]
                            and not self.connection.recv(1, socket.MSG_PEEK))

            def chunk(self, wire):
                self.wfile.write(f"{len(wire):x}\r\n".encode() + wire + b"\r\n")
                self.wfile.flush()

            def audio(self, state):
                self.close_connection = True
                self.send_response(200)
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                index = 0
                while (raw := state["pending"].get()) is not None:
                    if not fake.generate(self.gone):
                        return
                    msg = wire_event("sentence_start", index=index, utterance_id=f'{state["id"]}:{index}',
                                     raw=raw, spoken=fake.transform(raw))
                    # Chunk and frame boundaries deliberately differ.
                    self.chunk(msg[:3])
                    self.chunk(msg[3:])
                    fake.wait_on("pcm")
                    if fake.truncate_audio or index == fake.truncate_at:
                        self.chunk(framed(2, PCM)[:-1])
                        return
                    self.chunk(framed(2, PCM))
                    index += 1
                self.chunk(wire_event("end"))
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()

            def route(self):
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")
                path = self.path.split("/")[1:]
                action = ("delete" if self.command == "DELETE" else path[-1])
                with fake._lock:
                    fake.calls.append((self.command, self.path, body))
                if path == ["v1", "warm"] and self.command == "POST":
                    if fake.warm_delay:
                        fake.warm_release.wait(fake.warm_delay)
                    if fake.slot.locked():
                        return self.reply(200, {"ok": True, "skipped": True, "ms": 0.0})
                    if not fake.generate(self.gone):
                        self.close_connection = True
                        return
                    return self.reply(fake.warm_status, fake.warm_body if fake.warm_status == 200 else {"error": "Not found"})
                fake.wait_on(action)
                if fake.down:
                    return self.reply(503, {"error": "Test service down"})
                if path == ["health"] and self.command == "GET":
                    return self.reply(200, {"ok": True, "model_loaded": fake.loaded})
                if path == ["v1", "feedback"] and self.command == "POST":
                    fake.feedback.append(body)
                    return self.reply(200, {"ok": True})
                if path == ["v1", "sessions"] and self.command == "POST":
                    if not fake.loaded:
                        return self.reply(503, {"error": "Loading"})
                    sid = uuid4().hex
                    with fake._lock:
                        fake.sessions[sid] = {"id": sid, "pending": queue.Queue(), "text": "", "closed": False,
                                              "claimed": False}
                    return self.reply(200, {"session_id": sid})
                with fake._lock:
                    state = fake.sessions.get(path[2]) if len(path) >= 3 and path[:2] == ["v1", "sessions"] else None
                if state is None:
                    return self.reply(404, {"error": "Unknown session"})
                if len(path) == 3 and self.command == "DELETE":
                    with fake._lock:
                        fake.deleted.append(state["id"])
                        state["closed"] = True
                        while not state["pending"].empty():
                            try:
                                state["pending"].get_nowait()
                            except queue.Empty:
                                break
                        state["pending"].put_nowait(None)
                    return self.reply(200, {"sent_sentences": 0})
                if action == "audio" and self.command == "GET":
                    with fake._lock:
                        claimed, state["claimed"] = state["claimed"], True
                    return self.reply(409, {"error": "Already claimed"}) if claimed else self.audio(state)
                if action == "text" and self.command == "POST":
                    if fake.fail_text:
                        return self.reply(500, {"error": "Test synthesis failure"})
                    with fake._lock:
                        if state["closed"]:
                            return self.reply(409, {"error": "Text closed"})
                        pieces = _BOUNDARY.split(state["text"] + body.get("delta", ""))
                        done = body.get("done", False)
                        state["text"] = "" if done or body.get("flush") else pieces.pop()
                        pieces = [part.strip() for part in pieces if fake.transform(part.strip())]
                        for part in pieces:
                            state["pending"].put_nowait(part)
                        if done:
                            state["closed"] = True
                            state["pending"].put_nowait(None)
                    return self.reply(200, {"queued": len(pieces)})
                return self.reply(404, {"error": "Unknown route"})

            def handle_request(self):
                try:
                    self.route()
                except OSError:
                    self.close_connection = True

            do_POST = do_GET = do_DELETE = handle_request

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = False
        self.url = "http://127.0.0.1:%s" % self.server.server_port
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01},
                                       name="test-fake-speech")
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.over.set()
        self.warm_release.set()
        for _, release in self.gates.values():
            release.set()
        self.server.shutdown()
        with self._lock:
            for state in self.sessions.values():
                state["pending"].put_nowait(None)
        self.server.server_close()
        self.thread.join()
