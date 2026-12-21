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
import os
import queue
import threading
import time
from dataclasses import dataclass

MODE_ENV = "HERMES_MOBILE_VOICE_LANE"
PROVIDER_ENV = "HERMES_MOBILE_VOICE_LANE_PROVIDER"
MODEL_ENV = "HERMES_MOBILE_VOICE_LANE_MODEL"
MODES = ("off", "shadow", "on")
SENTINEL = "<<AGENT>>"
HOLD_CHARS = 16          # every lean reply is held this long before anything is pushed: the sentinel is never shown
LEAN_TIMEOUT = 6.0       # a lean call's whole budget, from its start
DECISION_TIMEOUT = 2.5   # `on`: no decision by then hands off (the agent would already be faster)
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


class HermesLaneModel(LaneModel):
    """The real lean call, built the way the latency probe built it (voice-native-measure/measure.py): Hermes's own
    credentialed client from `agent.auxiliary_client.resolve_provider_client`, streamed here because Hermes's
    `call_llm` does not stream. Imported lazily: nothing is imported or resolved until the first lean call."""

    def __init__(self, provider, model, *, max_tokens=MAX_TOKENS, timeout=LEAN_TIMEOUT):
        self.provider, self.model = provider, model
        self.max_tokens, self.timeout = max_tokens, timeout
        self._client = None
        self._lock = threading.Lock()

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
    """For tests: replies with `deltas` (`gap` seconds apart), or raises `error`, or hangs until cancelled."""

    def __init__(self, deltas=(), *, gap=0.0, error=None, hang=False, provider="fake", model="fake-lane"):
        self.deltas, self.gap, self.error, self.hang = list(deltas), gap, error, hang
        self.provider, self.model = provider, model
        self.calls = []
        self.started = threading.Event()
        self.cancelled = threading.Event()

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


def begin(turn, *, media=False, drive):
    """start_primary calls this instead of scheduling the agent drive itself. The turn is always driven exactly once:
    by `drive()` here, or by the lane when it answers (`on`). A lane fault never reaches the turn."""
    drive()
