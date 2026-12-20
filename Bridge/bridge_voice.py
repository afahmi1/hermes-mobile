"""Prometheus voice mode: speech transport, per-device sessions and live-turn policy."""

import http.client
import json
import os
import re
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
MAX_SESSIONS = 64
MAX_JOBS = 8
SIGNALS = frozenset({"interrupted", "repeat", "thumbs_up", "thumbs_down", "misheard"})
SESSIONS_PATH = "/m/voice/sessions"
SESSION_PATH = re.compile(SESSIONS_PATH + r"/(vs_[0-9a-f]+)(?:/(audio|attach|barge|say|feedback))?")


def frame(kind, payload):
    return _HEADER.pack(kind, len(payload)) + payload


def event(kind, **fields):
    return frame(1, json.dumps({"type": kind, **fields}, ensure_ascii=False, separators=(",", ":")).encode())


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

    def close(self, *, idle_only=False):
        with self.cond:
            if self.closed or (idle_only and (self.reader is not None or self.clock() < self.expires)):
                return False
            self.closed = True
            self.idle_timer.cancel()
            self.jobs.clear()
            self.cond.notify_all()
            return True

    def say(self, text, kind):
        with self.cond:
            if self.closed:
                raise VoiceError(404, "Unknown voice session.")
            if len(self.jobs) >= MAX_JOBS:
                raise VoiceError(429, "Voice playback is busy.")
            self.jobs.append((text, kind))
            self.cond.notify_all()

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
        self.service.call("POST", "/v1/feedback", fields)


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

    def close(self, session, *, idle_only=False):
        if session.close(idle_only=idle_only):
            with self.lock:
                self.live.pop(session.id, None)


SESSIONS = Sessions()


def route(handler, path):
    owner = handler.device_claims["did"]
    method = handler.command
    try:
        if path == SESSIONS_PATH and method == "POST":
            session = SESSIONS.create(owner, handler.json_body())
            return handler.send(200, {"voice_session": session.id, "rate": RATE, "format": "s16le", "channels": 1})
        match = SESSION_PATH.fullmatch(path)
        session = SESSIONS.get(owner, match[1]) if match else None
        if session is None:
            raise VoiceError(404, "Unknown voice session.")
        action = match[2]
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
