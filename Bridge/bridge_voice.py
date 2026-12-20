"""Prometheus voice mode: speech transport, per-device sessions and live-turn policy."""

import http.client
import json
import os
import struct
import threading
import time
from contextlib import closing
from urllib.parse import urlsplit


_HEADER = struct.Struct(">BI")
MAX_FRAME = 1024 * 1024
DEFAULT_URL = "http://127.0.0.1:9145"
CALL_TIMEOUT = 2.0
HEALTH_TIMEOUT = 1.0
HEALTH_TTL = 5.0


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
