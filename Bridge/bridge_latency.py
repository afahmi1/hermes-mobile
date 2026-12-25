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
    "lane_first_text",  # the fast voice lane's first lean text (bridge_lane), in `shadow` and `on` only
)
PHONE_FIELDS = ("speech_end_to_send_ms", "hold_ms")
PHONE_LIMIT = 60000
DRAFT_LABELS = ("used", "mismatch", "none")
# Why a reply was not spoken. The first four are the speech service's: it was silent too long, nothing listens there, it
# answered with an error, its audio broke off. Then: he talked over the reply or left before its first sound, no phone
# was reading the audio, the text had nothing to say in it.
SPEECH_ERRORS = ("timeout", "refused", "status", "stream", "stopped", "unread", "empty")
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
        self.model = self.provider = None  # the serving route, from live session.usage only
        self.session_model = self.session_provider = None  # the chat's own setting, from the receipt and the final usage
        self.warm = None  # a bridge_voice.WarmCall
        self.speech_error = None  # one of SPEECH_ERRORS
        # The fast voice lane's (lane, lane_error), fixed labels from bridge_lane; one tuple, swapped whole.
        self.lane_fields = (None, None)
        self.lane_saved = None  # a fast reply: "yes" | "no", whether its exchange was recorded in the chat
        # Voice drafts (bridge_lane_drafts): "used" | "mismatch" | "none", and for a used draft the ms its lean call
        # started before request_received. Set only while drafts are on.
        self.draft = self.draft_lead = None
        self.lock = threading.Lock()
        self.flushed = False

    def draft_result(self, label, lead_ms=None):
        """Never raises. `lead_ms` is kept only with "used"."""
        try:
            self.draft = label if label in DRAFT_LABELS else None
            self.draft_lead = lead_ms if self.draft == "used" and phone_ms(lead_ms) else None
        except Exception:
            _failed()

    def unspoken(self, why):
        """Never raises: a word outside the list is dropped."""
        self.speech_error = why if isinstance(why, str) and why in SPEECH_ERRORS else None

    def lane_result(self, lane=None, error=None):
        """Never raises. A row written before the lane's answer keeps whatever was set then (`pending`)."""
        try:
            self.lane_fields = (_label(lane), _label(error))
        except Exception:
            _failed()

    def lane_recorded(self, recorded):
        """A fast reply's exchange went into the chat (bridge_lane_sink) or not. Never raises."""
        self.lane_saved = "yes" if recorded else "no"

    def mark(self, stage, at=None):
        """First time wins. Never raises."""
        try:
            self.marks.setdefault(stage, time.monotonic() if at is None else at)
        except Exception:
            _failed()

    def receipt(self, receipt):
        """The prompt.submit receipt names the chat's own route, not necessarily the one that answers a voice turn."""
        try:
            if isinstance(receipt, dict):
                self.session_model = self.session_model or _label(receipt.get("model"))
                self.session_provider = self.session_provider or _label(receipt.get("provider"))
        except Exception:
            _failed()

    def usage(self, usage, live):
        """`live`: a mid-turn session.usage tick, whose model is the one running the turn (the gateway agent is
        on the voice route then). The usage on message.complete is read after the route is undone, so it is the
        chat's own model."""
        try:
            if isinstance(usage, dict):
                model = _label(usage.get("fallback_model")) or _label(usage.get("model"))
                provider = _label(usage.get("billing_provider")) or _label(usage.get("provider"))
                if live:
                    self.model = model or self.model
                    self.provider = provider or self.provider
                else:
                    self.session_model = self.session_model or model
                    self.session_provider = self.session_provider or provider
        except Exception:
            _failed()

    def warm_fields(self):
        call = self.warm
        if call is None:
            return {}
        label = call.label
        out = {"speech_warm": label or "pending"}
        if label and isinstance(call.ms, int):
            out["speech_warm_ms"] = call.ms
        return out

    def row(self, turn=None):
        marks = dict(self.marks)
        ms = {stage: max(0, round((marks[stage] - self.t0) * 1000)) for stage in STAGES if stage in marks}
        model, provider = self.model, self.provider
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
        if self.speech_error:
            out["speech_error"] = self.speech_error
        out.update(self.phone)
        if model:
            out["model"] = model
        if provider:
            out["provider"] = provider
        if self.session_model:
            out["session_model"] = self.session_model
        if self.session_provider:
            out["session_provider"] = self.session_provider
        lane, lane_error = self.lane_fields
        if lane:
            out["lane"] = lane
        if lane_error:
            out["lane_error"] = lane_error
        if self.lane_saved:
            out["lane_recorded"] = self.lane_saved
        if self.draft:
            out["draft"] = self.draft
            if self.draft_lead is not None:
                out["draft_lead_ms"] = self.draft_lead
        try:
            out.update(self.warm_fields())
        except Exception:
            _failed()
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
