"""Prometheus voice mode: speech transport, per-device sessions and live-turn policy."""

import http.client
import json
import os
import re
import select
import socket
import struct
import threading
import time
from collections import deque
from contextlib import closing
from urllib.parse import urlsplit
from uuid import uuid4


_HEADER = struct.Struct(">BI")
MAX_FRAME = 1024 * 1024
DEFAULT_URL = "http://127.0.0.1:9145"
CALL_TIMEOUT = 2.0
HEALTH_TIMEOUT = 1.0
HEALTH_TTL = 5.0
RATE = 24000
IDLE_SECONDS = 120
KEEPALIVE_SECONDS = 10.0
POLL_SECONDS = 0.1
MAX_READER_BYTES = 1024 * 1024
MAX_SESSIONS = 64
MAX_JOBS = 8
SIGNALS = frozenset({"interrupted", "repeat", "thumbs_up", "thumbs_down", "misheard"})
SESSIONS_PATH = "/m/voice/sessions"
SESSION_PATH = re.compile(SESSIONS_PATH + r"/(vs_[0-9a-f]+)(?:/(audio|attach|barge|say|feedback))?")


def frame(kind, payload):
    return _HEADER.pack(kind, len(payload)) + payload


def event(event_type, **fields):
    return frame(1, json.dumps({"type": event_type, **fields}, ensure_ascii=False, separators=(",", ":")).encode())


class FrameReader:
    """Decode arbitrary HTTP read boundaries without changing the frame payloads."""

    def __init__(self):
        self.pending = bytearray()

    def feed(self, chunk):
        self.pending.extend(chunk)
        offset = 0
        frames = []
        while len(self.pending) - offset >= _HEADER.size:
            kind, length = _HEADER.unpack_from(self.pending, offset)
            if length > MAX_FRAME:
                raise ValueError("Oversized speech frame")
            start = offset + _HEADER.size
            if len(self.pending) < start + length:
                break
            offset = start + length
            frames.append((kind, bytes(self.pending[start:offset])))
        del self.pending[:offset]
        return frames


class SpeechService:
    """Direct HTTP (no proxy, credentials or redirects) to the configured speech service."""

    def __init__(self, url):
        self.url = urlsplit(url)
        if (self.url.scheme not in ("http", "https") or not self.url.hostname
                or self.url.username is not None or self.url.query or self.url.fragment):
            raise ValueError("Bad speech service URL")

    def connection(self, timeout=CALL_TIMEOUT):
        cls = http.client.HTTPSConnection if self.url.scheme == "https" else http.client.HTTPConnection
        return cls(self.url.hostname, self.url.port, timeout=timeout)

    def path(self, suffix):
        return self.url.path.rstrip("/") + suffix

    def call(self, method, path, body=None, *, timeout=CALL_TIMEOUT):
        headers = {} if body is None else {"Content-Type": "application/json"}
        with closing(self.connection(timeout)) as conn:
            conn.request(method, self.path(path), None if body is None else json.dumps(body).encode(), headers)
            with conn.getresponse() as response:
                if not 200 <= response.status < 300:
                    raise OSError("Speech service HTTP %s" % response.status)
                data = json.loads(response.read(65537))
        if not isinstance(data, dict):
            raise ValueError("Expected a speech service JSON object")
        return data

    def healthy(self, timeout):
        data = self.call("GET", "/health", timeout=timeout)
        return data.get("model_loaded") is True and data.get("ok") is not False


def service_url():
    return os.environ.get("PVOICE_URL") or DEFAULT_URL


class Health:
    def __init__(self, clock=time.monotonic):
        self.clock = clock
        self.lock = threading.Lock()
        self.cache = None

    def available(self):
        url = service_url()
        with self.lock:
            if self.cache and self.cache[0] == url and self.clock() < self.cache[1]:
                return self.cache[2]
            try:
                healthy = SpeechService(url).healthy(HEALTH_TIMEOUT)
            except Exception:
                healthy = False
            self.cache = (url, self.clock() + HEALTH_TTL, healthy)
            return healthy


HEALTH = Health()


class VoiceError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def shutdown(sock):
    if sock is not None:
        try:
            sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass


class Reader:
    """Only the current reader can receive new frames. Never save audio for a later reader."""

    def __init__(self, sock):
        self.socket = sock
        self.frames = deque()
        self.size = 0
        self.pcm = False

    def clear(self):
        self.frames.clear()
        self.size = 0
        self.pcm = False

    def put(self, wire):
        if self.size + len(wire) > MAX_READER_BYTES:
            shutdown(self.socket)
            return
        self.frames.append(wire)
        self.size += len(wire)

    def take(self):
        wire = self.frames.popleft()
        self.size -= len(wire)
        return wire


class VoiceSession:
    def __init__(self, owner, service, options, expires, clock):
        self.id = "vs_" + uuid4().hex
        self.owner, self.service, self.options = owner, service, options
        self.expires, self.clock = expires, clock
        self.cond = threading.Condition()
        self.closed = False
        self.reader = None
        self.jobs = deque()
        self.idle_timer = None
        self.utterances = {}  # utterance ID -> upstream session ID, for feedback

    def close(self, *, idle_only=False, reader=None):
        with self.cond:
            if (self.closed or (reader is not None and self.reader is not reader)
                    or (idle_only and (self.reader is not None or self.clock() < self.expires))):
                return False
            self.closed = True
            if self.idle_timer:
                self.idle_timer.cancel()
            for job in self.jobs:
                job.stop()
            self.jobs.clear()
            if self.reader:
                self.reader.clear()
                self.reader.put(event("end"))
            self.cond.notify_all()
            return True

    def _launch(self, job):
        # Called under self.cond. Workers wait in FIFO order, so upstream sessions never interleave.
        if self.closed:
            raise VoiceError(404, "Unknown voice session.")
        if len(self.jobs) >= MAX_JOBS:
            raise VoiceError(429, "Voice playback is busy.")
        self.jobs.append(job)
        try:
            job.thread.start()
        except RuntimeError:
            self.jobs.remove(job)
            raise VoiceError(503, "Voice playback is unavailable.") from None

    def _finish(self, job):
        with self.cond:
            if job not in self.jobs:
                return
            self.jobs.remove(job)
            if self.reader:
                self.reader.pcm = False
                if job.turn_id:
                    self.reader.put(event("turn_end", turn_id=job.turn_id))
            self.cond.notify_all()

    def say(self, text, kind):
        with self.cond:
            self._launch(SpeechJob(self, text, kind))

    def deliver(self, job, wire, *, uid=None, pcm=False):
        with self.cond:
            if self.closed or job.stopped.is_set() or not self.jobs or self.jobs[0] is not job:
                return
            reader = self.reader
            if reader is None or (pcm and not reader.pcm):
                return
            if uid is not None:
                self.utterances[uid] = job.upstream_id
                if len(self.utterances) > 128:
                    del self.utterances[next(iter(self.utterances))]
                reader.pcm = True
            reader.put(wire)
            self.cond.notify_all()

    def claim(self, sock):
        with self.cond:
            if self.closed:
                return None
            if self.reader:
                shutdown(self.reader.socket)
            self.reader = Reader(sock)
            if self.idle_timer:
                self.idle_timer.cancel()
            self.cond.notify_all()
            return self.reader

    def feedback(self, body):
        signal = body.get("signal")
        if not isinstance(signal, str) or signal not in SIGNALS:
            raise VoiceError(400, "Unknown feedback signal.")
        fields = {"signal": signal}
        for key in ("utterance_id", "note"):
            if key in body:
                value = body[key]
                if value is not None and not isinstance(value, str):
                    raise VoiceError(400, f"Invalid {key}.")
                fields[key] = value
        with self.cond:
            upstream_id = self.utterances.get(fields.get("utterance_id"))
        if upstream_id is not None:
            fields["session_id"] = upstream_id
        self.service.call("POST", "/v1/feedback", fields)


class SpeechJob:
    """One upstream session. A feeder owns its lifecycle; a cancellable reader drains frames."""

    turn_id = None

    def __init__(self, session, text, kind):
        self.session = session
        self.text, self.kind = text, kind
        self.service = session.service
        self.upstream_id = None
        self.audio_socket = None
        self.audio_done = threading.Event()
        self.stopped = threading.Event()
        self.state = threading.Condition()
        self.tags = deque()  # one tag per queued upstream sentence, in service order
        self.last_activity = self.pending_since = 0.0
        self.partial = self.awaiting_pcm = self.finishing = False
        self.thread = threading.Thread(target=self.run, daemon=True, name="voice-feeder")

    def stop(self):
        self.stopped.set()
        with self.state:
            shutdown(self.audio_socket)
            self.state.notify_all()

    def _sentence(self, data):
        raw, uid = data["raw"], data["utterance_id"]
        with self.state:
            ready = self.state.wait_for(lambda: self.tags or self.stopped.is_set(), CALL_TIMEOUT)
            if self.stopped.is_set():
                return
            if not ready:
                raise ValueError("Unmatched speech sentence")
            kind, sent = self.tags.popleft()
            self.awaiting_pcm = True
        # A flush separates bridge-written lines from reply text. Verify raw, not normalized speech,
        # against the tagged write (the service may split a long line into multiple pieces).
        if not isinstance(raw, str) or not isinstance(uid, str) or (sent and (not raw.strip() or raw.strip() not in sent)):
            raise ValueError("Unexpected speech sentence")
        fields = {"index": data["index"], "utterance_id": uid, "kind": kind, "spoken": data["spoken"]}
        if self.turn_id:
            fields["turn_id"] = self.turn_id
        self.session.deliver(self, event("sentence_start", **fields), uid=uid)

    def _read_audio(self, path):
        try:
            if self.stopped.is_set():
                return
            with closing(self.service.connection()) as conn:
                conn.request("GET", self.service.path(path + "/audio"))
                sock = conn.sock
                if sock is None:
                    raise OSError("Speech audio socket unavailable")
                with self.state:
                    if self.stopped.is_set():
                        return
                    self.audio_socket = sock
                with conn.getresponse() as response:
                    if response.status != 200:
                        raise OSError("Speech audio unavailable")
                    # GET setup is bounded by the HTTP timeout. A live body can be silent while
                    # Hermes is thinking; the feeder bounds stalls only when audio is expected.
                    sock.settimeout(None)
                    decoder = FrameReader()
                    while not self.stopped.is_set() and (chunk := response.read1(65536)):
                        frames = decoder.feed(chunk)
                        with self.state:
                            self.last_activity = time.monotonic()
                            self.partial = bool(decoder.pending)
                        for kind, payload in frames:
                            if self.stopped.is_set():
                                return
                            if kind == 1:
                                data = json.loads(payload)
                                if data["type"] == "end":
                                    return  # upstream end is not the end of the phone session
                                if data["type"] == "sentence_start":
                                    self._sentence(data)
                            elif kind == 2:
                                with self.state:
                                    self.awaiting_pcm = False
                                self.session.deliver(self, frame(kind, payload), pcm=True)
        except Exception:
            pass  # an upstream failure stops only this job
        finally:
            with self.state:
                self.audio_socket = None
            self.audio_done.set()

    def send_text(self, path, text="", *, kind="reply", flush=False, done=False):
        if self.stopped.is_set() or self.audio_done.is_set():
            raise OSError("Speech is no longer streaming")
        result = self.service.call("POST", path + "/text", {"delta": text, "flush": flush, "done": done})
        count = result["queued"]
        if type(count) is not int or not 0 <= count <= 65536:
            raise ValueError("Invalid speech queue count")
        with self.state:
            if (count or done) and not (self.tags or self.awaiting_pcm or self.partial):
                self.pending_since = time.monotonic()
            self.tags.extend([(kind, text if kind != "reply" else "")] * count)
            self.finishing = done
            self.state.notify_all()

    def check_audio(self):
        with self.state:
            if (self.finishing or self.tags or self.awaiting_pcm or self.partial) and (
                    time.monotonic() >= max(self.pending_since, self.last_activity) + CALL_TIMEOUT):
                raise TimeoutError("Speech audio stalled")

    def produce(self, path):
        self.send_text(path, self.text, kind=self.kind, done=True)

    def run(self):
        pump = None
        path = None
        session = self.session
        try:
            with session.cond:
                session.cond.wait_for(lambda: self.stopped.is_set() or (session.jobs and session.jobs[0] is self))
            if self.stopped.is_set():
                return
            sid = self.service.call("POST", "/v1/sessions", session.options)["session_id"]
            if not isinstance(sid, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", sid):
                raise ValueError("Invalid upstream speech session ID")
            self.upstream_id = sid
            path = "/v1/sessions/" + sid
            if self.stopped.is_set():
                return
            thread = threading.Thread(target=self._read_audio, args=(path,), daemon=True, name="voice-upstream")
            thread.start()
            pump = thread
            self.produce(path)
            while not self.stopped.is_set() and not self.audio_done.wait(POLL_SECONDS):
                self.check_audio()
        except Exception:
            pass  # the text turn and phone session outlive a failed synthesis job
        finally:
            self.stop()
            if path:
                try:
                    self.service.call("DELETE", path)
                except Exception:
                    pass
            if pump:
                pump.join()
            session._finish(self)


class Sessions:
    def __init__(self, clock=time.monotonic):
        self.clock = clock
        self.lock = threading.Lock()
        self.live = {}

    def create(self, owner, body):
        options = {"rate": RATE}
        for key in ("voice", "tone"):
            if key in body:
                value = body[key]
                if not isinstance(value, str) or not 0 < len(value) <= 128:
                    raise VoiceError(400, f"Invalid {key}.")
                options[key] = value
        service = SpeechService(service_url())
        # Unlike advertisement, creation checks fresh health. An upstream session is allocated on first speech.
        if not service.healthy(CALL_TIMEOUT):
            raise VoiceError(503, "Speech service is not ready.")
        session = VoiceSession(owner, service, options, self.clock() + IDLE_SECONDS, self.clock)
        with self.lock:
            if len(self.live) >= MAX_SESSIONS:
                raise VoiceError(503, "Too many voice sessions.")
            timer = threading.Timer(IDLE_SECONDS, self.close, args=(session,), kwargs={"idle_only": True})
            timer.daemon = True
            timer.name = "voice-idle"
            session.idle_timer = timer
            self.live[session.id] = session
            timer.start()
        return session

    def get(self, owner, session_id):
        if not isinstance(session_id, str):
            return None
        with self.lock:
            session = self.live.get(session_id)
        if session is None or session.owner != owner:
            return None
        self.close(session, idle_only=True)
        return None if session.closed else session

    def close(self, session, *, idle_only=False, reader=None):
        if session.close(idle_only=idle_only, reader=reader):
            with self.lock:
                self.live.pop(session.id, None)


SESSIONS = Sessions()


def stream(handler, session, streams):
    try:
        with streams.watch(handler.device_claims, handler.authed, handler.connection) as valid:
            if not valid:
                if handler.registry_busy:
                    return handler.send(503, {"error": "Your Mac is busy for a moment. Trying again.", "retry": True})
                return handler.send(401, {"error": "Sign in again."})
            reader = session.claim(handler.connection)
            if reader is None:
                return handler.send(404, {"error": "Unknown voice session."})
            try:
                _write_stream(handler, session, reader)
            finally:
                SESSIONS.close(session, reader=reader)
    except OSError:
        pass  # the peer is gone (including a revoked grant or replaced reader)


def _write_stream(handler, session, reader):
    handler.close_connection = True
    handler.connection.settimeout(CALL_TIMEOUT)  # slow readers cannot strand a handler
    handler.send_response(200)
    handler.send_header("Content-Type", "application/x-prometheus-voice")
    handler.send_header("Cache-Control", "no-store")
    handler.send_header("X-Accel-Buffering", "no")
    handler.send_header("Connection", "close")
    handler.end_headers()
    deadline = time.monotonic() + KEEPALIVE_SECONDS
    while not select.select([reader.socket], [], [], 0)[0]:
        # A close-delimited response has no further request bytes; readability means the peer left
        # or is trying to pipeline on a socket we are closing. Don't wait for the next keepalive to clean up.
        with session.cond:
            if session.reader is not reader:
                return
            if reader.frames:
                wire = reader.take()
            elif session.closed:
                return
            elif (wait := deadline - time.monotonic()) <= 0:
                wire = event("keepalive")
            else:
                session.cond.wait(min(wait, POLL_SECONDS))
                continue
        handler.wfile.write(wire)
        handler.wfile.flush()
        deadline = time.monotonic() + KEEPALIVE_SECONDS


def route(handler, path, streams):
    owner = handler.device_claims["did"]
    method = handler.command
    try:
        if path == SESSIONS_PATH and method == "POST":
            session = SESSIONS.create(owner, handler.json_body())
            return handler.send(200, {"voice_session": session.id, "rate": RATE, "format": "s16le", "channels": 1})
        match = SESSION_PATH.fullmatch(path)
        if match is None:
            raise VoiceError(404, "Unknown voice session.")
        session = SESSIONS.get(owner, match[1])
        if session is None:
            raise VoiceError(404, "Unknown voice session.")
        action = match[2]
        if action == "audio" and method == "GET":
            return stream(handler, session, streams)
        if action is None and method == "DELETE":
            SESSIONS.close(session)
        elif action == "feedback" and method == "POST":
            session.feedback(handler.json_body())
        elif action == "say" and method == "POST":
            body = handler.json_body()
            text, kind = body.get("text"), body.get("kind")
            if not isinstance(text, str) or not text.strip() or len(text) > 8192 or kind not in ("status", "notice"):
                raise VoiceError(400, "Say requires text and a status or notice kind.")
            session.say(text, kind)
        else:
            raise VoiceError(405, "Method not allowed.")
    except VoiceError as exc:
        return handler.send(exc.status, {"error": str(exc)})
    except (ValueError, OSError, http.client.HTTPException):
        return handler.send(503, {"error": "Speech service is unavailable."})
    return handler.send(200, {"ok": True})
