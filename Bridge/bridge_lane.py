"""Fast voice lane, contract v1.4 (docs/voice/CONTRACT.md, "v1.4: fast lane and drafts").

`HERMES_MOBILE_VOICE_LANE`:
- `off` (default): v1.3 exactly. No lean client is ever built.
- `shadow`: every voice turn runs as v1.3. Beside it one lean call (spoken-style prompt, the chat's recent turns, no
  tools, streaming) runs on a daemon thread. Nothing from it reaches the turn, the phone, speech or any chat; only its
  decision and timings are recorded (latency row, `voice-lane-shadow.jsonl`).
- `on`: a conversational voice turn is answered by the lean call through the turn's normal events and speech path.
  A task hands off in place to the agent turn. `on` needs an ExchangeSink that can record the exchange in the chat;
  the default sink cannot, so `on` then behaves as `shadow`.
`HERMES_MOBILE_VOICE_LANE_PROVIDER` and `HERMES_MOBILE_VOICE_LANE_MODEL` name the lean route. Both are required: the
lane never reads or changes the chat's own model, effort or pick.
"""
import json
import os
import queue
import re
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timezone

import bridge_lane_context as ctx

MODE_ENV = "HERMES_MOBILE_VOICE_LANE"
PROVIDER_ENV = "HERMES_MOBILE_VOICE_LANE_PROVIDER"
MODEL_ENV = "HERMES_MOBILE_VOICE_LANE_MODEL"
MODES = ("off", "shadow", "on")
SENTINEL = "<<AGENT>>"
HOLD_CHARS = 16          # every lean reply is held this long before anything is pushed: the sentinel is never shown
LEAN_TIMEOUT = 6.0       # a lean call's whole budget, from its start
# `on`: no first sentence (or handoff) by then hands off. Smoke 2026-12-20, claude-sonnet-5-5, 10 calls: first text
# 563 to 2634 ms, first sentence out by 2910 ms at worst. A hung call is the target here, not a slow one.
DECISION_TIMEOUT = 4.0
FAIL_BACKOFF = 600.0     # any model failure turns the lane off for 10 minutes
MAX_TOKENS = 300
CODEX_EFFORT = "low"     # measured: the Codex API rejects "none" on some models; "low" is accepted


@dataclass(frozen=True)
class Settings:
    mode: str = "off"
    provider: str = ""
    model: str = ""

    @property
    def ready(self):
        """A lean call can be made: a lane mode and an explicit route."""
        return self.mode != "off" and bool(self.provider and self.model)


def settings(environ=None):
    env = os.environ if environ is None else environ
    mode = str(env.get(MODE_ENV) or "off").strip().lower()
    return Settings(mode if mode in MODES else "off", str(env.get(PROVIDER_ENV) or "").strip(),
                    str(env.get(MODEL_ENV) or "").strip())


class LaneModel:
    """The one thing the lane needs from a model."""
    provider = ""
    model = ""

    def stream(self, system, messages, cancel):
        """Yield the reply's text deltas for `system` and `messages` ([{role, content}], ending with the user's words).
        Return early once `cancel` (a threading.Event) is set. Raise on any failure."""
        raise NotImplementedError

    def ready(self):
        """True when a call can start at once (no client to build first)."""
        return True

    def warm(self):
        """Build whatever the first call needs. Raises on failure."""


class HermesLaneModel(LaneModel):
    """The real lean call, built the way the latency probe built it (voice-native-measure/measure.py): Hermes's own
    credentialed client from `agent.auxiliary_client.resolve_provider_client`, streamed here because Hermes's
    `call_llm` does not stream. Imported lazily: nothing is imported or resolved until the lane is used. A cold import
    took 1.8 s on his Mac, so the bridge warms it at start (prewarm) rather than on a voice turn."""

    def __init__(self, provider, model, *, max_tokens=MAX_TOKENS, timeout=LEAN_TIMEOUT):
        self.provider, self.model = provider, model
        self.max_tokens, self.timeout = max_tokens, timeout
        self._client = None
        self._lock = threading.Lock()

    def ready(self):
        return self._client is not None

    def warm(self):
        self.client()
        if self.provider == "anthropic":
            from agent.anthropic_adapter import build_anthropic_kwargs  # noqa: F401

    def client(self):
        with self._lock:
            if self._client is None:
                from agent.auxiliary_client import resolve_provider_client
                client, _ = resolve_provider_client(self.provider, self.model,
                                                    raw_codex=self.provider == "openai-codex")
                if client is None:
                    raise RuntimeError("Hermes has no client for the lane's provider.")
                self._client = client
            return self._client

    def reset(self):
        """After a failure: resolve again next time (an expired token, a changed credential)."""
        with self._lock:
            self._client = None

    def stream(self, system, messages, cancel):
        client = self.client()
        if self.provider == "anthropic":
            return self._anthropic(client, system, messages, cancel)
        if self.provider == "openai-codex":
            return self._codex(client, system, messages, cancel)
        return self._chat(client, system, messages, cancel)

    def _anthropic(self, client, system, messages, cancel):
        from agent.anthropic_adapter import build_anthropic_kwargs
        kwargs = build_anthropic_kwargs(model=self.model, messages=[{"role": "system", "content": system}, *messages],
                                        tools=None, max_tokens=self.max_tokens, reasoning_config={"enabled": False},
                                        tool_choice=None, is_oauth=getattr(client.chat.completions, "_is_oauth", False),
                                        base_url=None)
        kwargs.pop("stream", None)
        real = getattr(client, "_real_client", client)
        with real.messages.stream(**kwargs, timeout=self.timeout) as events:
            for event in events:
                if cancel.is_set():
                    return
                if event.type == "content_block_delta" and getattr(event.delta, "type", "") == "text_delta":
                    yield event.delta.text

    def _codex(self, client, system, messages, cancel):
        events = client.responses.create(model=self.model, instructions=system, store=False, stream=True,
                                         input=[{"role": m["role"], "content": m["content"]} for m in messages],
                                         reasoning={"effort": CODEX_EFFORT}, timeout=self.timeout)
        try:
            for event in events:
                if cancel.is_set():
                    return
                if getattr(event, "type", "") == "response.output_text.delta":
                    yield event.delta
        finally:
            getattr(events, "close", lambda: None)()

    def _chat(self, client, system, messages, cancel):
        extra = {"extra_body": {"thinking": {"type": "disabled"}}} if "deepseek" in self.provider else {}
        events = client.chat.completions.create(model=self.model, stream=True, max_tokens=self.max_tokens,
                                                messages=[{"role": "system", "content": system}, *messages],
                                                timeout=self.timeout, **extra)
        try:
            for chunk in events:
                if cancel.is_set():
                    return
                if chunk.choices and chunk.choices[0].delta.content:
                    yield chunk.choices[0].delta.content
        finally:
            getattr(events, "close", lambda: None)()


class FakeLaneModel(LaneModel):
    """For tests: replies with `deltas` (`gap` seconds apart), or raises `error`, or hangs until cancelled. `cold`:
    not ready until `warm()` runs (which raises `warm_error` if set)."""

    def __init__(self, deltas=(), *, gap=0.0, error=None, hang=False, provider="fake", model="fake-lane", cold=False,
                 warm_error=None):
        self.deltas, self.gap, self.error, self.hang = list(deltas), gap, error, hang
        self.provider, self.model = provider, model
        self.cold, self.warm_error, self.warms = cold, warm_error, 0
        self.calls = []
        self.started = threading.Event()
        self.cancelled = threading.Event()

    def ready(self):
        return not self.cold

    def warm(self):
        self.warms += 1
        if self.warm_error is not None:
            raise self.warm_error
        self.cold = False

    def stream(self, system, messages, cancel):
        self.calls.append((system, [dict(m) for m in messages]))
        self.started.set()
        if self.hang:
            cancel.wait(30)
            self.cancelled.set()
            return
        if self.error is not None:
            raise self.error
        for delta in self.deltas:
            if self.gap and cancel.wait(self.gap):
                self.cancelled.set()
                return
            yield delta


class Backoff:
    """Any model failure turns lean calls off for FAIL_BACKOFF seconds; the turn then runs as an agent turn."""

    def __init__(self, clock=time.monotonic):
        self.clock = clock
        self.until = 0.0
        self.lock = threading.Lock()

    def open(self):
        with self.lock:
            return self.clock() >= self.until

    def fail(self):
        with self.lock:
            self.until = self.clock() + FAIL_BACKOFF


BACKOFF = Backoff()
MODEL_FACTORY = HermesLaneModel  # (provider, model) -> LaneModel; tests put a fake here
_MODELS = {}
_MODELS_LOCK = threading.Lock()


def lane_model(cfg):
    """One model object per route, so a resolved client is reused. Never called in mode `off`."""
    key = (cfg.provider, cfg.model)
    with _MODELS_LOCK:
        model = _MODELS.get(key)
        if model is None:
            model = _MODELS[key] = MODEL_FACTORY(cfg.provider, cfg.model)
        return model


def model_failed(model):
    BACKOFF.fail()
    try:
        getattr(model, "reset", lambda: None)()
    except Exception:
        pass


_WARMING = set()
_WARMING_LOCK = threading.Lock()


def prewarm(cfg=None):
    """Build the lean client on a daemon thread so the first voice turn does not pay for it. Does nothing in mode
    `off`, without a route, or while the lane is paused. A failure pauses the lane like any model failure."""
    try:
        cfg = cfg or settings()
        if not cfg.ready or not BACKOFF.open():
            return None
        model = lane_model(cfg)
        if model.ready():
            return None
        with _WARMING_LOCK:
            if id(model) in _WARMING:
                return None
            _WARMING.add(id(model))
        thread = threading.Thread(target=_warm, args=(model,), daemon=True, name="voice-lane-warm")
        try:
            thread.start()
        except Exception:
            with _WARMING_LOCK:
                _WARMING.discard(id(model))
            return None
        return thread
    except Exception:
        return None


def _warm(model):
    try:
        model.warm()
    except Exception:
        model_failed(model)
    finally:
        with _WARMING_LOCK:
            _WARMING.discard(id(model))


class LaneTimeout(Exception):
    pass


class LaneFailure(Exception):
    pass


class LaneStopped(Exception):
    pass


class LaneStream:
    """One lean call on its own daemon thread. The reader waits with deadlines, so a hung provider never holds a turn;
    `close` cancels the call and wakes the reader at once."""

    def __init__(self, model, system, messages, clock=time.monotonic):
        self.clock = clock
        self.cancel = threading.Event()
        self.items = queue.Queue()
        self.thread = threading.Thread(target=self._run, args=(model, system, messages), daemon=True,
                                       name="voice-lane-call")
        self.thread.start()

    def _run(self, model, system, messages):
        try:
            for delta in model.stream(system, messages, self.cancel):
                if self.cancel.is_set():
                    break
                if delta:
                    self.items.put(("delta", str(delta)))
            self.items.put(("end", None))
        except BaseException as exc:  # noqa: BLE001 - a model fault is data here, never a crash
            self.items.put(("error", exc))

    def get(self, deadline):
        """The next text delta, or None at the end of the reply."""
        remaining = deadline - self.clock()
        if remaining <= 0:
            raise LaneTimeout()
        try:
            kind, value = self.items.get(timeout=remaining)
        except queue.Empty:
            raise LaneTimeout() from None
        if kind == "delta":
            return value
        if kind == "end":
            return None
        if kind == "stopped":
            raise LaneStopped()
        raise LaneFailure(type(value).__name__)

    def close(self):
        self.cancel.set()
        self.items.put(("stopped", None))

    def wake(self):
        """Wake the reader with an empty delta, so it takes its next deadline now (a voice draft just adopted)."""
        self.items.put(("delta", ""))


# ---- decision ----
# A lean reply has no tools, so a reply that says it did something, or is about to, is a lane error that hands off.
# Data, one (label, pattern) per line; Tests/test_voice_lane.py has a reply for each.
_I = r"\bI(?:\s*['’]ve|\s+have|\s*['’]ll\s+have)?\s+(?:just\s+|already\s+|now\s+|also\s+|quickly\s+|gone\s+ahead\s+and\s+)?"
_DONE_VERBS = (r"(?:checked|looked|sent|updated|added|created|scheduled|booked|saved|deleted|removed|emailed|texted|"
               r"messaged|ordered|cancell?ed|posted|uploaded|installed|fixed|searched|submitted|forwarded|replied|"
               r"pulled\s+up|went\s+ahead|took\s+care|made\s+the\s+changes?|changed|moved|renamed|restarted|ran|opened|"
               r"reviewed|verified|confirmed|wrote|edited|deployed|pushed|merged|committed|logged|noted|reminded|"
               r"set\s+(?:up|a|an|the|your|it|that|this)|called|paid|bought|downloaded|shared|copied|"
               r"did\s+(?:it|that|this))\b")
_HAVE_VERBS = r"(?:\s*['’]ve|\s+have)\s+(?:just\s+|already\s+|now\s+)?(?:read|found|run|done)\b"
_DONE = r"done\b(?!\s+(?:when|once|if|after|before|in|at|by|with|for|until|on|cooking|baking|resting))"
_START = r"(?:^|[.!?]\s+)"
_THINGS = r"(?:reminder|alarm|timer|event|meeting|appointment|email|message|text|note|file|order|booking|reservation|invite)"
ACTION_RULES = (
    ("action_claim", _I + _DONE_VERBS),
    ("action_claim", r"\bI" + _HAVE_VERBS),
    ("action_claim", r"(?:^|[.!?]\s+|,\s*)(?:ok(?:ay)?|alright|sure|great|perfect)?[,!.]?\s*(?:all\s+)?" + _DONE),
    ("action_claim", r"\b(?:it|that|this|everything|which)\s*(?:['’]s|\s+is|\s+has\s+been)\s+(?:all\s+|now\s+)?"
                     r"(?:" + _DONE + r"|sorted|handled|taken\s+care\s+of|sent|booked|scheduled|saved|updated|fixed|"
                     r"added|created|set\s+up|on\s+your\s+calendar)"),
    ("action_claim", r"\b" + _THINGS + r"\s+(?:is|has\s+been|was)\s+(?:now\s+|all\s+)?(?:set|sent|added|scheduled|"
                     r"booked|created|saved|updated|confirmed|placed|cancell?ed)\b"),
    ("action_claim", r"\b(?:you\s*['’]re|you\s+are|we\s*['’]re|we\s+are)\s+all\s+set\b"),
    ("action_claim", r"\bhas\s+been\s+(?:sent|added|scheduled|updated|booked|created|saved|deleted|cancell?ed|fixed|"
                     r"moved|removed|posted|submitted)\b"),
    ("action_claim", r"\bhere\s*(?:['’]s|\s+is)\s+what\s+I\s+(?:found|see|got)\b"),
    ("action_claim", r"\b(?:I\s+see|it\s+looks\s+like|looks\s+like)\s+(?:you\s+have|you\s*['’]ve\s+got|your\s+"
                     r"(?:calendar|inbox|email|schedule|files?|repo|build))\b"),
    ("action_promise", r"\blet\s+me\s+(?:just\s+|quickly\s+|go\s+)?(?:check|look|search|find|pull|grab|fetch|open|run|"
                       r"send|update|add|create|schedule|book|set|get|dig|confirm|verify|take\s+a\s+look)\b"),
    ("action_promise", r"\bI\s*(?:['’]ll|\s+will|\s*['’]m\s+going\s+to|\s+am\s+going\s+to)\s+(?:go\s+ahead\s+and\s+|"
                       r"quickly\s+|just\s+)?(?:check|look|search|find|pull|grab|fetch|open|run|send|update|add|create|"
                       r"schedule|book|set|dig|confirm|verify|email|text|message|remind|save|get\s+(?:that|it|this))\b"),
    ("action_promise", _START + r"(?:(?:give\s+me|just)\s+a\s+(?:sec(?:ond)?|moment|minute)|one\s+(?:sec(?:ond)?|moment)|"
                       r"hang\s+on|hold\s+on|bear\s+with\s+me)\b"),
    ("action_promise", r"(?:" + _START + r"|\bI\s*['’]m\s+|\bI\s+am\s+)(?:just\s+|now\s+)?(?:checking|pulling|digging|"
                       r"grabbing|fetching|searching|looking)\s+(?:(?:that|it|this)\s+up|into\s+(?:it|that|this)|"
                       r"on\s+(?:it|that|this)|(?:that|it|this|now)\b)"),
)
_RULES = tuple((label, re.compile(pattern, re.I)) for label, pattern in ACTION_RULES)
_SENTINEL = re.compile(r"<<\s*AGENT\s*>?>?", re.I)
_SENTINEL_WHOLE = re.compile(r"<<\s*AGENT\s*>>", re.I)
_BOUNDARY = re.compile(r"[.!?…](?:[\"'”’)\]]*)\s+")
MAX_SENTENCE_HOLD = 160  # a run-on first sentence is released at a word break after this many characters


def lane_error(text):
    """The lane error label for reply text that must not be spoken as a fast reply, or None."""
    if _SENTINEL.search(text):
        return "late_sentinel"
    for label, pattern in _RULES:
        if pattern.search(text):
            return label
    return None


def _releasable(held, final):
    if final:
        return len(held)
    last = 0
    for match in _BOUNDARY.finditer(held):
        last = match.end()
    if not last and len(held) > MAX_SENTENCE_HOLD:
        last = held.rfind(" ") + 1
    return last


class Decider:
    """A lean reply's deltas in, the lane's steps out; the same for `shadow` (recorded) and `on` (performed).
    Steps: ("handoff", label or None), ("start", None) just before the first text, ("text", chunk), ("end", None).
    The first HOLD_CHARS are held, so the sentinel is never released. After that, text is released in whole
    sentences, each checked first, so a claim in the first sentence hands off before anything is shown or spoken."""

    def __init__(self):
        self.held = self.released = ""
        self.decided = self.over = False
        self.label = None

    def _handoff(self, label):
        self.over, self.label = True, label
        return [("handoff", label)]

    def feed(self, delta="", final=False):
        if self.over:
            return []
        self.held += delta
        if not self.decided:
            text = self.held.lstrip()
            if _SENTINEL_WHOLE.match(text):
                return self._handoff(None)  # the whole sentinel is in: no need to wait for 16 characters or the end
            if len(text) < HOLD_CHARS and not final:
                return []
            if not text.strip():
                return self._handoff("empty")
            if text.startswith("<<") or _SENTINEL.match(text):
                return self._handoff(None)
            self.held, self.decided = text, True
        steps = []
        cut = _releasable(self.held, final)
        if cut:
            chunk, self.held = self.held[:cut], self.held[cut:]
            label = lane_error(self.released + chunk)
            if label:
                return self._handoff(label)
            if not self.released:
                steps.append(("start", None))
            self.released += chunk
            steps.append(("text", chunk))
        if final:
            if not self.released.strip():
                return self._handoff("empty")
            self.over = True
            steps.append(("end", None))
        return steps


def skip_reason(turn, media=False):
    """Deterministic agent cases (contract): no lean call for these. A chat with a turn running never gets here
    (start_primary refuses it, and the phone steers instead), and approvals and questions live inside running turns."""
    if not (getattr(turn, "voice_params", None) or {}).get("voice_turn"):
        return "not_voice"
    if media or getattr(turn, "media", None):
        return "attachments"
    if getattr(turn, "workspace", None):
        return "project"
    return None


def begin(turn, *, media=False, drive):
    """start_primary calls this instead of scheduling the agent drive itself. The turn is always driven exactly once:
    by `drive()` here, or by the lane when it answers (`on`). A lane fault never reaches the turn: the agent drive
    comes first, and the shadow call starts after it on its own thread. Every send ends the open voice drafts in its
    chat and voice session; in `on`, the draft it names may answer it instead (bridge_lane_drafts.use)."""
    cfg, shadow, draft = None, False, None
    try:
        draft = _take_draft(turn)
        cfg = settings()
        if cfg.mode != "off":
            reason = skip_reason(turn, media)
            if reason != "not_voice":
                chat = _chat(turn)
                if cfg.mode == "on" and _sink_ready(chat, getattr(turn, "submission", None)):
                    if draft is not None and DRAFTS is not None and DRAFTS.use(draft, turn, chat, reason, drive):
                        return  # the draft's lean reply answers it, or its handoff already drove the agent turn
                    _drop_draft(draft)  # not used: gone before this send's own lean call starts
                    if _start_on(turn, cfg, chat, reason, drive):
                        return  # the lane answers, or drives this same turn itself on a handoff
                else:
                    shadow = reason is None  # `on` without a sink that can record behaves as `shadow`
    except Exception:
        shadow = False
    finally:
        _drop_draft(draft)  # unused: dropped as if it never existed (a no-op once this turn adopted it)
    drive()
    if shadow:
        _start_shadow(turn, cfg)


def _take_draft(turn):
    try:
        return DRAFTS.take(turn) if DRAFTS is not None else None
    except Exception:
        return None


def _drop_draft(draft):
    if draft is not None:
        try:
            draft.cancel()
        except Exception:
            pass


def end_drafts(turn):
    """A turn that does not start through begin (bridge_turns.start_turn) still ends the open drafts in its chat."""
    _drop_draft(_take_draft(turn))


# ---- shadow ----
SHADOW_NAME = "voice-lane-shadow.jsonl"
SHADOW_KEEP = 200
SHADOW_PATH = None        # set by the bridge: () -> the shadow file's path in its state directory
WATCH_SECONDS = 3 * 3600  # a turn's own deadline
WATCH_POLL = 0.25         # the watcher polls `turn.done`; it never takes the turn's lock while the turn runs
_SHADOW_LOCK = threading.Lock()


class Slots:
    """At most one lean call in flight per chat."""

    def __init__(self):
        self.lock = threading.Lock()
        self.busy = set()

    def take(self, key):
        with self.lock:
            if key in self.busy:
                return False
            self.busy.add(key)
            return True

    def give(self, key):
        with self.lock:
            self.busy.discard(key)


SLOTS = Slots()


def _chat(turn):
    return ctx.Chat(turn.profile, turn.home, turn.sid)


def _ms(lat, at, base=None):
    origin = lat.t0 if lat is not None else base
    return None if origin is None or at is None else max(0, round((at - origin) * 1000))


def _result(lat, lane=None, error=None):
    if lat is not None:
        lat.lane_result(lane, error)


def append_shadow(path, record, keep=SHADOW_KEEP):
    """One JSON line. The file keeps its newest `keep` lines and is readable by this user only (0600)."""
    line = json.dumps(record, ensure_ascii=False, separators=(",", ":"))
    with _SHADOW_LOCK:
        try:
            lines = path.read_text(encoding="utf-8").splitlines()
        except FileNotFoundError:
            lines = []
        lines = (lines + [line])[-keep:]
        tmp = path.with_name(path.name + ".tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)


def _start_shadow(turn, cfg):
    try:
        if not cfg.ready:
            _result(getattr(turn, "latency", None), None, "unconfigured")
            return
        threading.Thread(target=_shadow, args=(turn, cfg, _chat(turn)), daemon=True, name="voice-lane-shadow").start()
    except Exception:
        pass


def _shadow(turn, cfg, chat):
    """The lean call beside the real turn, with the same words. It pushes nothing and speaks nothing; it records
    its decision in the latency row and, once the turn ends, one line in the shadow file."""
    lat = getattr(turn, "latency", None)
    words, started = turn.text, time.monotonic()
    out = {"decision": None, "error": None, "raw": "", "first": None, "total": None}
    try:
        _result(lat, None, "pending")
        key = (chat.profile, chat.sid)
        if not BACKOFF.open():
            out["error"] = "unavailable"
        elif not SLOTS.take(key):
            out["error"] = "busy"
        else:
            try:
                _shadow_call(cfg, chat, words, lat, out)
            finally:
                SLOTS.give(key)
        _result(lat, {"fast": "shadow_fast", "handoff": "shadow_handoff"}.get(out["decision"]), out["error"])
    except Exception:
        _result(lat, None, "fault")
    try:
        _watch(turn, chat, lambda agent: _shadow_line(cfg, words, lat, started, out, agent))
    except Exception:
        pass


def _shadow_call(cfg, chat, words, lat, out):
    model = lane_model(cfg)
    if not model.ready():
        try:
            model.warm()  # off the turn's path; the timings below start once the client exists
            out["cold"] = True
        except Exception:
            out["decision"], out["error"] = "handoff", "model_error"
            model_failed(model)
            return
    stream = None
    try:
        stream = LaneStream(model, ctx.system_prompt(SENTINEL), ctx.HISTORY.messages(chat, words))
        decider, deadline = Decider(), time.monotonic() + LEAN_TIMEOUT
        while not decider.over:
            delta = stream.get(deadline)
            if delta:
                if out["first"] is None and delta.strip():
                    out["first"] = time.monotonic()
                    if lat is not None:
                        lat.mark("lane_first_text", out["first"])
                out["raw"] += delta
            for step, value in decider.feed(delta or "", delta is None):
                if step == "handoff":
                    out["decision"], out["error"] = "handoff", value
                elif step == "end":
                    out["decision"] = "fast"
    except (LaneTimeout, LaneFailure) as exc:
        out["decision"], out["error"] = "handoff", "timeout" if isinstance(exc, LaneTimeout) else "model_error"
        model_failed(model)
    finally:
        if stream is not None:
            stream.close()
        out["total"] = time.monotonic()


def _agent_outcome(turn):
    events = turn.events
    lat = getattr(turn, "latency", None)
    names = [str(e.get("tool_name") or "tool") for e in events if e.get("event") == "tool.started"]
    end = next((e for e in reversed(events) if e.get("event") in ("run.completed", "run.failed", "run.cancelled")), None)
    reply = ""
    if end is not None and end["event"] == "run.completed":
        reply = end.get("output") or "".join(e.get("delta") or "" for e in events if e.get("event") == "message.delta")
    first = _ms(lat, lat.marks.get("first_text_delta")) if lat is not None else None
    return {"first": first, "tools": len(names), "names": names, "reply": reply, "end": end and end["event"]}


def _watch(turn, chat, then=None):
    """Off the turn's path: wait for the turn to end, hand its outcome to `then`, and keep the chat's lean history
    current with the exchange the turn really had."""
    deadline = time.monotonic() + WATCH_SECONDS
    while not turn.done and time.monotonic() < deadline:
        time.sleep(WATCH_POLL)
    if not turn.done:
        return
    agent = _agent_outcome(turn)
    if then is not None:
        try:
            then(agent)
        except Exception:
            pass
    if agent["end"] == "run.completed":
        ctx.HISTORY.record(chat, turn.text, agent["reply"], agent["names"])


def _shadow_line(cfg, words, lat, started, out, agent):
    path = SHADOW_PATH() if SHADOW_PATH is not None else None
    if path is None:
        return
    at = lat.started_at if lat is not None else datetime.now(timezone.utc)
    append_shadow(path, {
        "t": at.strftime("%Y-%m-%dT%H:%M:%S.") + "%03dZ" % (at.microsecond // 1000),
        "words": words, "decision": out["decision"], "lane_error": out["error"], "reply": out["raw"][:200],
        "lean_first_text_ms": _ms(lat, out["first"], started), "lean_total_ms": _ms(lat, out["total"], started),
        "agent_first_text_ms": agent["first"], "agent_tools": agent["tools"], "agent_end": agent["end"],
        "cold": bool(out.get("cold")), "provider": cfg.provider, "model": cfg.model})


# ---- on ----
class ExchangeSink:
    """Where a fast reply's exchange is recorded, so the next agent turn and every client see it. The lane answers a
    turn only while `can_record(chat, submission_id)` is true. This default records nothing, so `on` behaves as
    `shadow`. The real one is bridge_lane_sink.SessionExchangeSink (HERMES_MOBILE_VOICE_LANE_RECORD=1).
    `records`: whether this sink can record at all (`can_record` still decides per chat). Voice drafts
    (bridge_lane_drafts) are offered only with such a sink, the same condition that keeps `on` from acting as
    `shadow`."""

    records = False

    def can_record(self, chat, submission_id=None):
        """`submission_id`: the send asking, so its own turn does not count as one running in the chat."""
        return False

    def record(self, chat, submission_id, user_text, reply_text, model):
        """Record the user's words and the lean reply, once per submission. True when recorded."""
        return False


SINK = ExchangeSink()
DRAFTS = None  # voice drafts (bridge_lane_drafts, wired by its install()): begin hands every send to it; None: none
STALL_TIMEOUT = 4.0  # `on`, once text went out: the longest wait for the next delta before the reply ends there
RESTART_ERROR = "The bridge restarted during this voice reply. Say it again."


def _sink_ready(chat, submission_id=None):
    try:
        return bool(SINK.can_record(chat, submission_id))
    except Exception:
        return False


def _start_on(turn, cfg, chat, reason, drive):
    """`on` with a sink that can record. True when the lane took the turn: it answers, or drives the same turn as the
    agent turn on a handoff. False: the caller drives it now (a deterministic agent case or no lean call possible)."""
    lat = getattr(turn, "latency", None)
    turn.lane_label = "agent"  # run.started for every agent-driven spoken turn in `on`
    if reason is not None:
        _result(lat, "agent", None)
        return False
    error = None if cfg.ready else "unconfigured"
    if error is None and not BACKOFF.open():
        error = "unavailable"
    if error is None and not lane_model(cfg).ready():
        prewarm(cfg)
        error = "cold"  # building the client would cost this turn more than the agent takes: warm it for the next
    key = (chat.profile, chat.sid)
    if error is None and not SLOTS.take(key):
        error = "busy"
    if error is not None:
        _result(lat, "agent", error)
        return False
    run = LaneRun(turn, cfg, chat, drive)
    try:
        if turn.journal is not None:
            turn.journal.lane(turn, "fast")  # restored_turn never re-drives these words as an agent turn
        turn.lane_run = run
        threading.Thread(target=run.run, daemon=True, name="voice-lane").start()
    except Exception:
        SLOTS.give(key)
        turn.lane_run = None
        try:
            if turn.journal is not None:
                turn.journal.lane(turn, None)
        except Exception:
            pass
        _result(lat, "agent", "fault")
        return False
    return True


class LaneRun:
    """`on`: the lean reply answers the turn through the turn's own events, so the voice tap speaks it as it would an
    agent reply. On the sentinel, a lane error, or a model failure or timeout before any text went out, the SAME turn
    is driven as the agent turn with the original words: one prompt.submit, the same turn id, nothing lean shown."""

    def __init__(self, turn, cfg, chat, drive, words=None):
        self.turn, self.cfg, self.chat, self.drive = turn, cfg, chat, drive
        self.words = turn.text if words is None else words  # what the lean model answers
        self.slot = (chat.profile, chat.sid)  # the chat's lean slot this run holds (_start_on took it); None: none
        self.lat = getattr(turn, "latency", None)
        self.lock = threading.Lock()
        self.state = "lean"  # -> "agent" (handed off), "done" (answered) or "stopped" (Stop from the phone)
        self.stream = None
        self.decider = Decider()

    def stop(self):
        """Stop from the phone. "stopped": the lean reply owned the turn and ends cancelled, recording nothing.
        "done": it had already answered. None: the agent turn owns it now (the normal stop applies)."""
        with self.lock:
            if self.state != "lean":
                return "done" if self.state in ("done", "stopped") else None
            self.state = "stopped"
            stream = self.stream
        self.turn.stop_requested = True
        if stream is not None:
            stream.close()
        return "stopped"

    def _push(self, name, **fields):
        with self.lock:
            if self.state != "lean":
                return False
            self.turn.push(name, **fields)
            return True

    def _leave(self, state):
        with self.lock:
            if self.state != "lean":
                return False
            self.state = state
            return True

    def run(self):
        handed_off = False
        try:
            handed_off = self._run()
        except Exception:
            handed_off = self._fault()
        finally:
            if self.stream is not None:
                self.stream.close()
            self._release()
        if handed_off:
            try:
                _watch(self.turn, self.chat)  # the agent's exchange goes into the lean history when it ends
            except Exception:
                pass

    def _release(self):
        if self.slot is not None:
            SLOTS.give(self.slot)

    def _fault(self):
        with self.lock:
            if self.state != "lean":
                return False  # whatever moved the turn on already ended it or drove it
        try:
            if self.decider.released:
                return self._answered("fault")
            return self._handoff("fault")
        except Exception:
            return False

    def _run(self):
        model = lane_model(self.cfg)
        messages = ctx.HISTORY.messages(self.chat, self.words)
        with self.lock:
            if self.state == "lean":
                self.stream = LaneStream(model, ctx.system_prompt(SENTINEL), messages)
        if self.stream is None:
            return self._stopped()
        decide_by = time.monotonic() + DECISION_TIMEOUT
        while True:
            try:
                delta = self.stream.get(self._deadline(decide_by))
            except LaneStopped:
                return self._stopped()
            except (LaneTimeout, LaneFailure) as exc:
                return self._failed(model, exc)
            if delta and delta.strip():
                self._first_text()
            for step, value in self.decider.feed(delta or "", delta is None):
                if step == "handoff":
                    return self._handoff(value)
                if step == "end":
                    return self._answered(None)
                if not self._emit(step, value):
                    return self._stopped()

    def _deadline(self, decide_by):
        return time.monotonic() + STALL_TIMEOUT if self.decider.released else decide_by

    def _failed(self, model, exc):
        model_failed(model)
        label = "timeout" if isinstance(exc, LaneTimeout) else "model_error"
        if self.decider.released:
            return self._answered(label)  # he heard whole sentences already: end there
        return self._handoff(label)

    def _first_text(self):
        if self.lat is not None:
            self.lat.mark("lane_first_text")

    def _emit(self, step, value):
        """One released step, ("start", None) or ("text", chunk), as the turn's event. False: no longer the lane's."""
        if step == "start":
            return self._push("run.started", requested=self.turn.choice, applied=False, model_status=None, lane="fast")
        return self._push("message.delta", delta=value)

    def _close(self, event):
        try:
            if self.turn.journal is not None:
                self.turn.journal.terminal(self.turn, {"event": event})
        except Exception:
            pass
        self.turn.finish()
        return False

    def _stopped(self):
        _result(self.lat, "fast", None)
        self.turn.push("run.cancelled", output=self.decider.released)
        return self._close("run.cancelled")

    def _handoff(self, label):
        if not self._leave("agent"):
            return self._stopped()
        if self.stream is not None:
            self.stream.close()
        _result(self.lat, "handoff", label)
        self.turn.lane_started = bool(self.decider.released)  # the phone has run.started: a handoff adds no event
        try:
            if self.turn.journal is not None:
                self.turn.journal.lane(self.turn, "handoff")  # a restart now re-drives it, as the agent turn it is
        except Exception:
            pass
        try:
            self.drive()
        except Exception:  # the turn loop is gone (shutdown): end the turn rather than leave the phone waiting
            self.turn.push("run.failed", error="Hermes couldn't start this reply.")
            return self._close("run.failed")
        return True

    def _answered(self, label):
        if not self._leave("done"):
            return self._stopped()
        text = self.decider.released
        _result(self.lat, "fast", label)
        route = {"model": self.cfg.model, "provider": self.cfg.provider}
        if self.lat is not None:
            self.lat.usage(route, True)
        self.turn.served = dict(route)
        # Recorded before run.completed: when the phone (or anything watching) sees the turn end, the chat already
        # holds the exchange, and the latency row always gets its label. A warm write takes a few milliseconds.
        try:
            recorded = bool(SINK.record(self.chat, self.turn.submission, self.turn.text, text, self.cfg.model))
        except Exception:
            recorded = False
        self.turn.lane_recorded = recorded
        if self.lat is not None:
            self.lat.lane_recorded(recorded)
        self.turn.push("run.completed", output=text, runtime=dict(route),
                       requested_model=(self.turn.choice or {}).get("model"), outcome="completed")
        ctx.HISTORY.record(self.chat, self.turn.text, text)  # recorded or not, the next lean call knows it was said
        return self._close("run.completed")


# ---- reading the shadow file ----
def shadow_summary(lines):
    """Lane accuracy and speed on real turns, for deciding on `on`. A fast decision whose agent turn used tools, and a
    plain sentinel whose agent turn used none, are the two kinds of wrong lane worth reading."""
    def med(values):
        values = sorted(values)
        return values[len(values) // 2] if values else None

    fast = [line for line in lines if line.get("decision") == "fast"]
    handoff = [line for line in lines if line.get("decision") == "handoff"]
    errors = {}
    for line in lines:
        if line.get("lane_error"):
            errors[line["lane_error"]] = errors.get(line["lane_error"], 0) + 1
    lean = [line["lean_first_text_ms"] for line in lines
            if isinstance(line.get("lean_first_text_ms"), int) and not line.get("cold")]
    agent = [line["agent_first_text_ms"] for line in lines if isinstance(line.get("agent_first_text_ms"), int)]
    return {"turns": len(lines), "fast": len(fast), "handoff": len(handoff), "lane_errors": errors,
            "fast_but_agent_used_tools": sum(1 for line in fast if (line.get("agent_tools") or 0) > 0),
            "sentinel_but_agent_used_no_tools": sum(1 for line in handoff
                                                    if line.get("lane_error") is None and line.get("agent_tools") == 0),
            "lean_first_text_ms": {"median": med(lean), "worst": max(lean, default=None)},
            "agent_first_text_ms": {"median": med(agent), "worst": max(agent, default=None)}}


def main(argv):
    import argparse
    from pathlib import Path
    state = os.environ.get("HERMES_MOBILE_STATE_DIR") or str(
        Path(os.environ.get("HERMES_HOME") or Path.home() / ".hermes") / "mobile")
    parser = argparse.ArgumentParser(description="Read the fast voice lane's shadow file.")
    parser.add_argument("--shadow", action="store_true", help="the last turns and the summary (the default)")
    parser.add_argument("--path", default=str(Path(state) / SHADOW_NAME))
    parser.add_argument("--last", type=int, default=20)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    try:
        lines = [json.loads(line) for line in Path(args.path).read_text(encoding="utf-8").splitlines() if line.strip()]
    except FileNotFoundError:
        print("No shadow file at %s. Is HERMES_MOBILE_VOICE_LANE=shadow set, and has a voice turn run?" % args.path)
        return 1
    summary = shadow_summary(lines)
    if args.json:
        print(json.dumps({"summary": summary, "last": lines[-args.last:]}, ensure_ascii=False, indent=1))
        return 0
    for line in lines[-args.last:]:
        print("%s  %-8s %-14s lean %5s ms  agent %5s ms  tools %-3s  %-40.40s -> %.40s" % (
            line.get("t", "?")[:19], line.get("decision") or "-", line.get("lane_error") or "",
            line.get("lean_first_text_ms") if line.get("lean_first_text_ms") is not None else "-",
            line.get("agent_first_text_ms") if line.get("agent_first_text_ms") is not None else "-",
            line.get("agent_tools") if line.get("agent_tools") is not None else "-",
            " ".join(str(line.get("words", "")).split()), " ".join(str(line.get("reply", "")).split())))
    print(json.dumps(summary, indent=1))
    return 0


if __name__ == "__main__":
    import sys
    sys.exit(main(sys.argv[1:]))
