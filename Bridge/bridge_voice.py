"""Prometheus voice mode: speech transport, per-device sessions and live-turn policy."""

import functools
import http.client
import json
import math
import os
import queue
import re
import select
import socket
import struct
import sys
import threading
import time
import weakref
from collections import deque
from contextlib import closing
from dataclasses import dataclass
from urllib.parse import urlsplit
from uuid import uuid4

import bridge_lane_drafts
import bridge_latency


_HEADER = struct.Struct(">BI")
MAX_FRAME = 1024 * 1024
DEFAULT_URL = "http://127.0.0.1:9145"
CALL_TIMEOUT = 2.0
SPEECH_WAIT = 10.0  # how long the service may be silent about a sentence it was given: a cold model, or a busy one
HEALTH_TIMEOUT = 1.0
HEALTH_TTL = 5.0
RATE = 24000
IDLE_SECONDS = 120
KEEPALIVE_SECONDS = 10.0
POLL_SECONDS = 0.1
MAX_READER_BYTES = 1024 * 1024
MAX_SESSIONS = 64
MAX_JOBS = 8
MAX_TURN_EVENTS = 4096  # a fast model writes hundreds of deltas while its speech job waits for a cold service
SIGNALS = frozenset({"interrupted", "repeat", "thumbs_up", "thumbs_down", "misheard"})
SESSIONS_PATH = "/m/voice/sessions"
SESSION_PATH = re.compile(SESSIONS_PATH + r"/(vs_[0-9a-f]+)(?:/(audio|attach|barge|say|feedback))?")
DRAFT_PATH = re.compile(SESSIONS_PATH + r"/(vs_[0-9a-f]+)/draft(?:/([^/]+))?")  # contract v1.4 drafts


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


class SpeechStatus(OSError):
    """The speech service answered, with an error."""

    def __init__(self, status):
        super().__init__("Speech service HTTP %s" % status)
        self.status = status


def speech_error(exc):
    """The word of bridge_latency.SPEECH_ERRORS for an exception a speech job ended with."""
    if isinstance(exc, TimeoutError):
        return "timeout"
    if isinstance(exc, SpeechStatus):
        return "status"
    return "refused" if isinstance(exc, ConnectionRefusedError) else "stream"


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
                    raise SpeechStatus(response.status)
                data = json.loads(response.read(65537))
        if not isinstance(data, dict):
            raise ValueError("Expected a speech service JSON object")
        return data

    def healthy(self, timeout):
        data = self.call("GET", "/health", timeout=timeout)
        return data.get("model_loaded") is True and data.get("ok") is not False


def service_url():
    return os.environ.get("PVOICE_URL") or DEFAULT_URL


WARM_TIMEOUT = 30.0  # the service drops a warm whose caller hangs up, so a short limit leaves a cold model cold
WARM_BACKOFF = 600.0


class WarmCall:
    """One `POST /v1/warm`. `label` is None until it returns, then warmed, skipped, timeout or unavailable."""

    def __init__(self, label=None):
        self.label, self.ms = label, None


class Warmer:
    """Fire-and-forget speech model warm-up. Never raises, never blocks, holds no session lock while it calls.
    An older service's 404 pauses calls for WARM_BACKOFF seconds. Nothing else does: a service that was too slow, or
    down a moment ago, is the one that needs the next call. One call is in flight at a time."""

    def __init__(self, clock=time.monotonic):
        self.clock = clock
        self.lock = threading.Lock()
        self.until = 0.0
        self.current = None

    def fire(self, service):
        try:
            with self.lock:
                if self.current is not None:
                    return self.current  # a slow call is still out: do not stack more
                if self.clock() < self.until:
                    return WarmCall("unavailable")
                call = self.current = WarmCall()
            threading.Thread(target=self._run, args=(service, call), daemon=True, name="voice-warm").start()
            return call
        except Exception:
            with self.lock:
                self.current = None
            return None

    def _run(self, service, call):
        label, ms, unknown = "unavailable", None, False
        try:
            data = service.call("POST", "/v1/warm", {}, timeout=WARM_TIMEOUT)
            value = data.get("ms")
            if isinstance(value, (int, float)) and not isinstance(value, bool) and 0 <= value < 3600000:
                ms = round(value)
            if data.get("ok") is True:
                label = "skipped" if data.get("skipped") is True else "warmed"
        except TimeoutError:
            label = "timeout"
        except Exception as exc:
            unknown = getattr(exc, "status", None) == 404
        try:
            call.ms = ms
            with self.lock:
                if unknown:
                    self.until = self.clock() + WARM_BACKOFF
                self.current = None
            call.label = label  # last: readers treat a label as "done"
        except Exception:
            pass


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


@dataclass(frozen=True)
class Write:
    text: str = ""
    kind: str = "reply"
    flush: bool = False
    done: bool = False


PROGRESS_AGE = 4.0
PROGRESS_INTERVAL = 10.0
WORD_CAP = 60
CHAT_POINTER = "The rest is in the chat."
TERMINAL = frozenset({"run.completed", "run.failed", "run.cancelled"})
SPOKEN_EVENTS = TERMINAL | {"message.delta", "tool.started", "tool.completed", "approval.request", "clarify.request"}
_CODE_TOOL = re.compile(r"^(terminal|execute_code|process|patch|write_file|read_file|search_files|code|shell|run)")
_WEB_TOOL = re.compile(r"search|fetch|extract|weather|news|http")
_SEARCH_TOOL = re.compile(r"^(web_search|search_web|google_search|browser_search|search)")
_READ_TOOL = re.compile(r"^(web_extract|read_file|search_files|fetch|extract|browser)")
_TOKENS = re.compile(r"\s+|\S+")
_WORD = re.compile(r"[^\W_]", re.UNICODE)
_ABBREVIATIONS = frozenset({"dr.", "mr.", "mrs.", "ms.", "prof.", "sr.", "jr.", "vs.", "e.g.", "i.e."})
_FENCE = re.compile(r"^(`{3,}|~{3,})")
_PROGRESS = {
    "code": ("Still on it, working through the details now.", "Still working, putting it all together."),
    "default": ("Still working on it.", "Still on it, this one takes a little while."),
    "read": ("Still researching, reading through the details now.", "Still reading, pulling out what matters."),
    "search": ("Still researching, looking through sources now.", "Still researching, comparing what I found."),
}


def _progress_kind(name):
    if _READ_TOOL.search(name) and not name.startswith("browser_search"):
        return "read"
    if _SEARCH_TOOL.search(name):
        return "search"
    return "code" if _CODE_TOOL.search(name) else "default"


def _sentence_end(token):
    end = token.rstrip("\"'”’)]}*_~`")
    return end.lower() not in _ABBREVIATIONS and end.endswith((".", "!", "?", "…", "。", "！", "？", "؟"))


def _prompt(name, fields):
    if name == "approval.request":
        lead, detail = "Hermes wants approval to", fields.get("description") or fields.get("command") or "continue"
    else:
        lead, detail = "Hermes asks", fields.get("question") or "for clarification"
    detail = " ".join(str(detail).split())[:146].rstrip(" .?!;。！？")
    detail = re.sub(r"[.!?。！？]+(?=\s)", ",", detail)
    return f"{lead} {detail}; you can answer on screen."


class SpeechPolicy:
    """Turn events and a clock in, ordered speech writes out. No I/O or threads."""

    def __init__(self, clock=time.monotonic):
        self.clock = clock
        self.started = clock()
        self.tools = {}  # name -> start times, including parallel calls of the same tool
        self.last_progress_at = float("-inf")
        self.last_progress = None
        self.has_reply = self.finished = self.capped = False
        self.dirty = self.in_think = False
        self.words = 0
        self.word_tail = self.tag_tail = self.fence = ""
        self.line_start = True

    def deadline(self):
        if self.finished or self.has_reply:
            return float("inf")
        if not self.tools:
            return float("inf")
        return max(min(starts[0] for starts in self.tools.values()) + PROGRESS_AGE,
                   self.last_progress_at + PROGRESS_INTERVAL)

    def tick(self, now=None):
        now = self.clock() if now is None else now
        if self.finished or self.has_reply:
            return []
        writes = []
        tool = min(self.tools, key=lambda name: self.tools[name][0]) if self.tools else ""
        if (tool and now >= self.tools[tool][0] + PROGRESS_AGE
                and now >= self.last_progress_at + PROGRESS_INTERVAL):
            first, second = _PROGRESS[_progress_kind(tool)]
            self.last_progress = second if self.last_progress == first else first
            self.last_progress_at = now
            writes.append(Write(self.last_progress, "progress", flush=True))
        return writes

    def _visible(self, delta):
        """Don't leak inline thinking, including a tag split across provider deltas."""
        todo, self.tag_tail = self.tag_tail + delta, ""
        visible = []
        while todo:
            tag = "</think>" if self.in_think else "<think>"
            before, found, after = todo.partition(tag)
            if found:
                if not self.in_think:
                    visible.append(before)
                self.in_think = not self.in_think
                todo = after
                continue
            for size in range(min(len(todo), len(tag) - 1), 0, -1):
                if todo.endswith(tag[:size]):
                    self.tag_tail, todo = todo[-size:], todo[:-size]
                    break
            if not self.in_think:
                visible.append(todo)
            break
        return "".join(visible)

    def _reply(self, delta="", *, boundary=False, final=False):
        if self.capped:
            return []
        text, self.word_tail = self.word_tail + delta, ""
        pieces, writes = [], []
        for token in _TOKENS.finditer(text):
            word = token[0]
            if word.isspace():
                self.line_start |= "\n" in word
                if not self.fence:
                    pieces.append(word)
            elif token.end() == len(text) and not boundary:
                self.word_tail = word
                break  # may be in the middle of a word or an abbreviation
            else:
                fence = _FENCE.match(word) if self.line_start else None
                closes = False
                if self.fence:
                    if fence and word.startswith(self.fence) and not word.strip(self.fence[0]):
                        self.fence = ""
                elif fence:
                    self.fence = fence[0]
                    # Use the service's normalizer line here so an approval or flush in the
                    # middle of a block cannot end up inside the upstream's Markdown fence.
                    pieces.append("It's on screen. ")
                    self.words += 3
                    closes = True
                else:
                    pieces.append(word)
                    self.words += bool(_WORD.search(word))
                    closes = _sentence_end(word)
                self.line_start = False
                if self.words >= WORD_CAP and closes:
                    self.capped = True
            if self.capped:
                break
        if final and self.words >= WORD_CAP:
            self.capped = True
        if pieces:
            writes.append(Write("".join(pieces)))
            self.dirty = True
        if (boundary or self.capped) and self.dirty:
            writes.append(Write(flush=True))
            self.dirty = False
        if self.capped:
            writes.append(Write(CHAT_POINTER, flush=True))
        return writes

    def handle(self, name, fields, now=None):
        if self.finished:
            return []
        now = self.clock() if now is None else now
        if name == "message.delta":
            delta = self._visible(fields.get("delta") or "")
            self.has_reply |= bool(delta.strip())
            return self._reply(delta)
        if name == "tool.started":
            tool = str(fields.get("tool_name") or "tool").lower()
            self.tools.setdefault(tool, deque()).append(now)
            return self._reply(boundary=True) + self.tick(now)
        if name == "tool.completed":
            tool = str(fields.get("tool_name") or "tool").lower()
            if tool in self.tools:
                self.tools[tool].popleft()
                if not self.tools[tool]:
                    del self.tools[tool]
            return []
        if name in ("approval.request", "clarify.request"):
            writes = self._reply(boundary=True)
            if not self.capped:
                writes.append(Write(_prompt(name, fields), "prompt", flush=True))
            return writes
        if name in TERMINAL:
            self.finished = True
            return self._reply(boundary=True, final=True) + [Write(done=True)]
        return []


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
        self.tags = deque()  # per frame: the latency record to stamp when its PCM is written, or None
        self.last_tag = None
        self.size = 0
        self.pcm = False

    def clear(self):
        self.frames.clear()
        self.tags.clear()
        self.size = 0
        self.pcm = False

    def put(self, wire, tag=None):
        if self.size + len(wire) > MAX_READER_BYTES:
            shutdown(self.socket)
            return
        self.frames.append(wire)
        self.tags.append(tag)
        self.size += len(wire)

    def take(self):
        wire = self.frames.popleft()
        self.last_tag = self.tags.popleft()
        self.size -= len(wire)
        return wire


class VoiceSession:
    def __init__(self, owner, service, options, expires, clock, warm=None):
        self.id = "vs_" + uuid4().hex
        self.warm = warm
        self.owner, self.service, self.options = owner, service, options
        self.expires, self.clock = expires, clock
        self.cond = threading.Condition()
        self.closed = False
        self.reader = None
        self.jobs = deque()
        self.idle_timer = None
        self.utterances = {}  # utterance ID -> upstream session ID, for feedback
        self.attached = weakref.WeakSet()
        self.interrupted = False

    def _cancel_jobs(self):
        for job in self.jobs:
            job.fail("stopped")
            job.stop()
        self.jobs.clear()
        self.cond.notify_all()

    def close(self, *, idle_only=False):
        with self.cond:
            if self.closed or (idle_only and (self.reader is not None or self.clock() < self.expires)):
                return False
            self.closed = True
            if self.idle_timer:
                self.idle_timer.cancel()
            self._cancel_jobs()
            if self.reader:
                self.reader.clear()
                self.reader.put(event("end"))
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

    def attach(self, turn, *, sending=False, latency=None):
        # The tap also runs under turn.cond, so attach has a precise live-event boundary.
        with turn.cond, self.cond:
            if self.closed or turn.restored or turn.done or turn._terminal:
                raise VoiceError(404, "That reply is no longer running.")
            if turn in self.attached:
                return  # retries (including after barge) do not restart speech
            if getattr(turn, "_voice_job", None) is not None:
                raise VoiceError(409, "That reply already has a voice session.")
            if sending and latency is not None:
                turn.latency = latency  # before the job exists: the job reads it once
            job = TurnSpeech(self, turn)
            self._launch(job)
            turn._voice_job = job
            self.attached.add(turn)
            if sending:
                turn.voice_params = {"voice_turn": True}
                if self.interrupted:
                    turn.voice_params["interrupted"] = True
                    self.interrupted = False

    def begin_send(self, turn, latency=None, draft=None):
        # Contract v1.4 drafts: the send ends this voice session's open draft, and may use the one it names
        # (`voice.draft`). bridge_lane.begin reads this when the turn starts.
        turn.voice_draft = (self.id, self.owner, draft if isinstance(draft, str) else None)
        try:
            if self.warm is not None:
                call = self.warm.fire(self.service)
                if latency is not None:
                    latency.warm = call
        except Exception:
            pass  # warm-up is a courtesy: it never touches the send
        try:
            self.attach(turn, sending=True, latency=latency)
        except Exception:
            pass  # a voice session may close between send validation and admission

    def barge(self, body):
        fields = {"signal": "interrupted"}
        if "utterance_id" in body:
            uid = body["utterance_id"]
            if uid is not None and not isinstance(uid, str):
                raise VoiceError(400, "Invalid utterance_id.")
            fields["utterance_id"] = uid
        if "heard_ms" in body:
            heard = body["heard_ms"]
            if heard is not None and (type(heard) not in (int, float) or heard < 0
                                      or (type(heard) is float and not math.isfinite(heard))):
                raise VoiceError(400, "Invalid heard_ms.")
            fields["heard_ms"] = heard
        with self.cond:
            if self.closed:
                raise VoiceError(404, "Unknown voice session.")
            self.interrupted = True
            upstream_id = self.utterances.get(fields.get("utterance_id"))
            if not upstream_id and self.jobs:
                upstream_id = self.jobs[0].upstream_id
            if not upstream_id and self.utterances:
                upstream_id = self.utterances[next(reversed(self.utterances))]
            if self.reader:
                self.reader.clear()
                self.reader.put(event("flushed"))
                for job in self.jobs:
                    if job.turn_id:
                        self.reader.put(event("turn_end", turn_id=job.turn_id))
            self._cancel_jobs()
        if upstream_id:
            fields["session_id"] = upstream_id
        try:
            self.service.call("POST", "/v1/feedback", fields)
        except Exception:
            pass  # the flush has already happened, even if its feedback couldn't be recorded

    def deliver(self, job, wire, *, uid=None, pcm=False):
        """True when the frame is on its way to the phone."""
        with self.cond:
            if self.closed or job.stopped.is_set() or not self.jobs or self.jobs[0] is not job:
                return False
            reader = self.reader
            if reader is None or (pcm and not reader.pcm):
                return False
            if uid is not None:
                self.utterances[uid] = job.upstream_id
                if len(self.utterances) > 128:
                    del self.utterances[next(iter(self.utterances))]
                reader.pcm = True
            reader.put(wire, job.lat if pcm else None)
            if pcm and job.lat is not None:
                job.lat.mark("phone_first_pcm_queued")
            self.cond.notify_all()
            return True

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
    """One upstream session, opened with the first text. A feeder owns its lifecycle; a cancellable reader drains
    frames. No text is sent twice: the service may have taken what timed out here, and he would hear it again."""

    turn_id = None
    lat = None  # a bridge_latency.Latency for a voice turn's job

    def __init__(self, session, text, kind):
        self.session = session
        self.text, self.kind = text, kind
        self.service = session.service
        self.upstream_id = self.path = self.pump = None
        self.audio_socket = None
        self.audio_done = threading.Event()
        self.stopped = threading.Event()
        self.state = threading.Condition()
        self.tags = deque()  # one tag per queued upstream sentence, in service order
        self.last_activity = self.pending_since = 0.0
        self.partial = self.awaiting_pcm = self.finishing = False
        self.listening = False  # the service has accepted the audio stream
        self.speaking = None  # the kind of the piece whose audio is coming in
        self.made = self.heard = False  # audio of the reply itself: the service made some, the phone was sent some
        self.error = None  # one of bridge_latency.SPEECH_ERRORS
        self.thread = threading.Thread(target=self.run, daemon=True, name="voice-feeder")

    def stop(self):
        self.stopped.set()
        with self.state:
            shutdown(self.audio_socket)
            self.state.notify_all()

    def fail(self, why):
        """`why`: a word or an exception. The first one is the cause; the ones after it follow from it."""
        with self.state:
            if self.error is None:
                self.error = why if isinstance(why, str) else speech_error(why)

    def owed(self):
        """Called under self.state: the service has something to send."""
        return self.finishing or self.tags or self.awaiting_pcm or self.partial

    def left(self):
        """Seconds the service still has, counted from the text it owes audio for or from the last it sent."""
        return max(self.pending_since, self.last_activity) + SPEECH_WAIT - time.monotonic()

    def _sentence(self, data):
        raw, uid = data["raw"], data["utterance_id"]
        with self.state:
            ready = self.state.wait_for(lambda: self.tags or self.stopped.is_set(), SPEECH_WAIT)
            if self.stopped.is_set():
                return
            if not ready:
                raise ValueError("Unmatched speech sentence")
            kind, sent = self.tags.popleft()
            self.speaking = kind
            self.awaiting_pcm = True
        # A flush separates bridge-written lines from reply text. Verify raw, not normalized speech,
        # against the tagged write (the service may split a long line into multiple pieces).
        if not isinstance(raw, str) or not isinstance(uid, str) or (sent and (not raw.strip() or raw.strip() not in sent)):
            raise ValueError("Unexpected speech sentence")
        if self.lat is not None and kind == "reply":
            self.lat.sentences += 1
        fields = {"index": data["index"], "utterance_id": uid, "kind": kind, "spoken": data["spoken"]}
        if self.turn_id:
            fields["turn_id"] = self.turn_id
        self.session.deliver(self, event("sentence_start", **fields), uid=uid)

    def _read_audio(self):
        try:
            if self.stopped.is_set():
                return
            with closing(self.service.connection()) as conn:
                conn.request("GET", self.service.path(self.path + "/audio"))
                sock = conn.sock
                if sock is None:
                    raise OSError("Speech audio socket unavailable")
                # A busy service can be late with its headers, and a live body is silent while Hermes is thinking.
                # The feeder bounds both, and only while audio is expected.
                sock.settimeout(None)
                with self.state:
                    if self.stopped.is_set():
                        return
                    self.audio_socket = sock
                with conn.getresponse() as response:
                    if response.status != 200:
                        raise SpeechStatus(response.status)
                    with self.state:
                        self.listening = True
                        self.state.notify_all()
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
                                if self.lat is not None:
                                    self.lat.mark("speech_first_pcm")
                                with self.state:
                                    self.awaiting_pcm = False
                                sent = self.session.deliver(self, frame(kind, payload), pcm=True)
                                if self.speaking == "reply":
                                    self.made, self.heard = True, self.heard or sent
                    raise OSError("Speech audio ended early")
        except Exception as exc:
            self.fail(exc)  # an upstream failure stops only this job
        finally:
            with self.state:
                self.audio_socket = None
                self.audio_done.set()
                self.state.notify_all()

    def _post(self, path, body):
        return self.service.call("POST", path, body, timeout=max(0.1, self.left()))

    def _open(self):
        """The upstream session, with its audio stream up before any text goes in."""
        sid = self._post("/v1/sessions", self.session.options)["session_id"]
        if not isinstance(sid, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", sid):
            raise ValueError("Invalid upstream speech session ID")
        self.upstream_id, self.path = sid, "/v1/sessions/" + sid
        pump = threading.Thread(target=self._read_audio, daemon=True, name="voice-upstream")
        pump.start()
        self.pump = pump
        with self.state:
            if not self.state.wait_for(lambda: self.listening or self.audio_done.is_set() or self.stopped.is_set(),
                                       max(0.1, self.left())):
                raise TimeoutError("Speech audio did not open")

    def send_text(self, text="", *, kind="reply", flush=False, done=False, ready=None):
        """`ready`: when the text came. SPEECH_WAIT counts from there, not from when the service took it."""
        if self.path is None and not text.strip():
            return  # nothing was said yet, so there is nothing to flush or to end
        with self.state:
            if not self.owed():
                self.pending_since = time.monotonic() if ready is None else ready
        if self.path is None:
            self._open()
        if self.stopped.is_set() or self.audio_done.is_set():
            raise OSError("Speech is no longer streaming")
        if self.lat is not None and text.strip():
            self.lat.mark("speech_request_sent")
        count = self._post(self.path + "/text", {"delta": text, "flush": flush, "done": done})["queued"]
        if type(count) is not int or not 0 <= count <= 65536:
            raise ValueError("Invalid speech queue count")
        with self.state:
            self.tags.extend([(kind, text if kind != "reply" else "")] * count)
            self.finishing = done
            self.state.notify_all()

    def check_audio(self):
        with self.state:
            if self.owed() and self.left() <= 0:
                raise TimeoutError("Speech audio stalled")

    def produce(self):
        self.send_text(self.text, kind=self.kind, done=True)

    def run(self):
        session = self.session
        try:
            with session.cond:
                session.cond.wait_for(lambda: self.stopped.is_set() or (session.jobs and session.jobs[0] is self))
            self.last_activity = time.monotonic()  # its turn now: the wait behind another job is not the service's
            if not self.stopped.is_set():
                self.produce()
            while self.path and not self.stopped.is_set() and not self.audio_done.wait(POLL_SECONDS):
                self.check_audio()
        except Exception as exc:
            self.fail(exc)  # the text turn and phone session outlive a failed synthesis job
        finally:
            self.stop()
            if self.path:
                try:
                    self.service.call("DELETE", self.path)
                except Exception:
                    pass
            if self.pump:
                self.pump.join()
            session._finish(self)


class TurnSpeech(SpeechJob):
    def __init__(self, session, turn):
        super().__init__(session, "", "reply")
        self.turn, self.turn_id = turn, turn.id
        self.inbox = queue.Queue(maxsize=MAX_TURN_EVENTS)
        self.overflow = threading.Event()
        self.policy = SpeechPolicy()
        self.lat = getattr(turn, "latency", None)

    def enqueue(self, name, fields):
        if not self.stopped.is_set():
            try:
                self.inbox.put_nowait((name, fields, time.monotonic()))
            except queue.Full:
                self.overflow.set()

    def produce(self):
        while not self.stopped.is_set() and not self.audio_done.is_set():
            if self.overflow.is_set():
                raise TimeoutError("Speech is too far behind the reply")
            self.check_audio()
            wait = min(POLL_SECONDS, max(0.0, self.policy.deadline() - time.monotonic()))
            at = None
            try:
                name, fields, at = self.inbox.get(timeout=wait)
            except queue.Empty:
                if self.turn.done and self.inbox.empty():
                    writes = self.policy.handle("run.completed", {})
                else:
                    writes = self.policy.tick()
            else:
                writes = self.policy.handle(name, fields, at)
                if self.lat is not None and self.policy.has_reply:
                    self.lat.mark("first_text_delta", at)
            for item in writes:
                if self.lat is not None and item.kind == "reply" and item.text.strip():
                    self.lat.mark("first_sentence_ready")
                    self.lat.chars += len(item.text)
                self.send_text(item.text, kind=item.kind, flush=item.flush, done=item.done, ready=at)
            if self.policy.finished:
                return

    def unspoken(self):
        """Why the phone got no sound of this reply, or lost the end of it: one of bridge_latency.SPEECH_ERRORS. None
        for a spoken reply, a turn without one, and one he talked over or left once he had heard some of it."""
        if self.error not in (None, "stopped"):
            return self.error
        # A job stopped while it waited behind another has not looked at its text yet.
        text = self.policy.has_reply or any(name == "message.delta" for name, _, _ in list(self.inbox.queue))
        if self.heard or not text:
            return None
        return self.error or ("unread" if self.made else "empty")

    def report(self):
        try:
            why = self.unspoken()
            if why is None:
                return
            if self.lat is not None:
                self.lat.unspoken(why)
            print("%s voice: the reply of %s was %s: %s" % (time.strftime("%Y-%m-%d %H:%M:%S"), self.turn_id,
                  "cut short" if self.heard else "not spoken", why), file=sys.stderr, flush=True)
        except Exception:
            pass

    def run(self):
        try:
            super().run()
        finally:
            self.report()
            if self.lat is not None:
                self.lat.flush(self.turn)  # the speech job is over: file I/O is off the turn path
            with self.turn.cond:
                if getattr(self.turn, "_voice_job", None) is self:
                    del self.turn._voice_job


def tap(turn, name, fields):
    """Only live pushes; no service call, thread start, or session lock on the turn path."""
    job = getattr(turn, "_voice_job", None)
    if job is not None and name in SPOKEN_EVENTS:
        if job.lat is not None:
            if name == "tool.started":
                job.lat.tools += 1
                job.lat.mark("first_tool_started")
            elif name in TERMINAL:
                job.lat.mark("turn_finished")
        job.enqueue(name, fields)


class Sessions:
    def __init__(self, clock=time.monotonic):
        self.clock = clock
        self.lock = threading.Lock()
        self.live = {}
        self.warm = Warmer(clock)

    def _arm_idle(self, session):
        session.expires = self.clock() + IDLE_SECONDS
        timer = threading.Timer(IDLE_SECONDS, self.close, args=(session,), kwargs={"idle_only": True})
        timer.daemon = True
        timer.name = "voice-idle"
        session.idle_timer = timer
        timer.start()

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
        session = VoiceSession(owner, service, options, self.clock() + IDLE_SECONDS, self.clock, self.warm)
        with self.lock:
            if len(self.live) >= MAX_SESSIONS:
                raise VoiceError(503, "Too many voice sessions.")
            self._arm_idle(session)
            self.live[session.id] = session
        self.warm.fire(service)  # after the lock; returns at once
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
            try:
                bridge_lane_drafts.STORE.end_session(session.id)  # its voice draft dies with it
            except Exception:
                pass

    def disconnect(self, session, reader):
        with session.cond:
            if not session.closed and session.reader is reader:
                session.reader = None
                session._cancel_jobs()
                self._arm_idle(session)


SESSIONS = Sessions()


def warm_up():
    """The phone armed its wake phrase or was opened: he may speak next. Returns at once and never raises."""
    try:
        SESSIONS.warm.fire(SpeechService(service_url()))
    except Exception:
        pass


def prepare_send(request, owner, received=None, sink=None):
    """`received` is the monotonic time the send arrived; `sink` the voice-latency file (None: no row)."""
    voice = request.get("voice")
    if isinstance(voice, dict):
        session = SESSIONS.get(owner, voice.get("session"))
        if session:
            try:
                latency = bridge_latency.Latency(received, sink, bridge_latency.phone_fields(voice))
            except Exception:
                latency = None  # a recorder fault never blocks the send
            return functools.partial(session.begin_send, latency=latency, draft=voice.get("draft"))
    return None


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
                SESSIONS.disconnect(session, reader)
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
        if reader.last_tag is not None:
            reader.last_tag.mark("phone_first_pcm_written")
            reader.last_tag = None
        deadline = time.monotonic() + KEEPALIVE_SECONDS


def _draft(handler, owner, method, session_id, draft_id):
    """Contract v1.4 drafts. Both routes are 404 while drafts are off (the capability is absent then). DELETE always
    answers ok: the draft may have ended already, and only this device's own open draft is ever dropped."""
    if not bridge_lane_drafts.enabled():
        raise VoiceError(404, "Voice drafts are off.")
    if method == "DELETE" and draft_id is not None:
        session = SESSIONS.get(owner, session_id)
        if session is not None:
            bridge_lane_drafts.STORE.cancel(owner, session.id, draft_id)
        return handler.send(200, {"ok": True})
    if method != "POST" or draft_id is not None:
        raise VoiceError(405, "Method not allowed.")
    session = SESSIONS.get(owner, session_id)
    if session is None:
        raise VoiceError(404, "Unknown voice session.")
    try:
        opened = bridge_lane_drafts.STORE.open(owner, session, handler.json_body())
    except bridge_lane_drafts.DraftError as exc:
        raise VoiceError(exc.status, str(exc)) from None
    except Exception:
        raise VoiceError(503, "Voice drafts are unavailable.") from None  # no draft; the send runs without one
    return handler.send(202, {"draft_id": opened})


def route(handler, path, streams, get_turn):
    owner = handler.device_claims["did"]
    method = handler.command
    try:
        if path == SESSIONS_PATH and method == "POST":
            session = SESSIONS.create(owner, handler.json_body())
            return handler.send(200, {"voice_session": session.id, "rate": RATE, "format": "s16le", "channels": 1})
        draft = DRAFT_PATH.fullmatch(path)
        if draft is not None:
            return _draft(handler, owner, method, draft[1], draft[2])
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
        elif action == "attach" and method == "POST":
            turn_id = handler.json_body().get("turn_id")
            turn = get_turn(turn_id) if get_turn and isinstance(turn_id, str) else None
            if turn is None:
                raise VoiceError(404, "That reply is no longer running.")
            session.attach(turn)
        elif action == "barge" and method == "POST":
            session.barge(handler.json_body())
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
