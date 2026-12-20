"""Per-turn latency record for voice turns: numbers and fixed labels only, no text, chat id or device name.

One Latency object rides on a voice turn (`turn.latency`). `mark` is a clock read and a dict write; it never
raises and never blocks. The row is written once, after the turn's speech job ends, by `flush`.
Rows are read with `python3 Bridge/bridge_diagnostics.py --kind voice-latency`.
"""
import re
import threading
import time
from datetime import datetime, timedelta, timezone

STAGES = (
    "request_received", "gateway_connected", "prompt_submitted", "first_event", "first_reasoning",
    "first_tool_started", "first_text_delta", "first_sentence_ready", "speech_request_sent",
    "speech_first_pcm", "phone_first_pcm_queued", "phone_first_pcm_written", "turn_finished",
)
PHONE_FIELDS = ("speech_end_to_send_ms", "hold_ms")
PHONE_LIMIT = 60000
_LABEL = re.compile(r"[A-Za-z0-9 ._:/@+-]{1,64}")
FAILURES = 0  # swallowed recorder failures since the bridge started


def _failed():
    global FAILURES
    FAILURES += 1


def phone_ms(value):
    return type(value) is int and 0 <= value < PHONE_LIMIT


def phone_fields(voice):
    """The phone's own clock facts from the send's `voice` object. Anything else is ignored."""
    try:
        return {key: voice[key] for key in PHONE_FIELDS if phone_ms(voice.get(key))}
    except Exception:
        _failed()
        return {}


def _label(value):
    return value.strip() if isinstance(value, str) and _LABEL.fullmatch(value.strip() or "?!") else None


class Latency:
    def __init__(self, received=None, sink=None, phone=None):
        mono = time.monotonic()
        self.t0 = mono if received is None else received
        self.started_at = datetime.now(timezone.utc) - timedelta(seconds=max(0.0, mono - self.t0))
        self.sink = sink
        self.phone = phone or {}
        self.marks = {"request_received": self.t0}
        self.tools = self.chars = self.sentences = 0
        self.model = self.provider = None
        self.lock = threading.Lock()
        self.flushed = False

    def mark(self, stage, at=None):
        """First time wins. Never raises."""
        try:
            self.marks.setdefault(stage, time.monotonic() if at is None else at)
        except Exception:
            _failed()

    def receipt(self, receipt):
        try:
            if isinstance(receipt, dict):
                self.model = self.model or _label(receipt.get("model"))
                self.provider = self.provider or _label(receipt.get("provider"))
        except Exception:
            _failed()

    def row(self, turn=None):
        marks = dict(self.marks)
        ms = {stage: max(0, round((marks[stage] - self.t0) * 1000)) for stage in STAGES if stage in marks}
        served = getattr(turn, "served", None)
        served = served if isinstance(served, dict) else {}
        model = _label(served.get("model")) or self.model
        provider = _label(served.get("provider")) or self.provider
        out = {
            "v": 1,
            "started_at": self.started_at.strftime("%Y-%m-%dT%H:%M:%S.") + "%03dZ" % (self.started_at.microsecond // 1000),
            "ms": ms,
            "tools": self.tools,
            "reply_chars": self.chars,
            "sentences": self.sentences,
            "phone_timing": bool(self.phone),
            "phone_pcm": "written" if "phone_first_pcm_written" in ms else "queued" if "phone_first_pcm_queued" in ms else "none",
            "end": "finished" if "turn_finished" in ms else "cut",
            "write_failures": FAILURES,
        }
        out.update(self.phone)
        if model:
            out["model"] = model
        if provider:
            out["provider"] = provider
        return out

    def flush(self, turn=None):
        """Write the row once. Called off the hot path; every failure is swallowed and counted."""
        try:
            with self.lock:
                if self.flushed or self.sink is None:
                    return
                self.flushed = True
            import bridge_diagnostics
            if not bridge_diagnostics.append_latency(self.sink, self.row(turn)):
                _failed()
        except Exception:
            _failed()
