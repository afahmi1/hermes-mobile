"""Voice drafts, contract v1.4 (docs/voice/CONTRACT.md, "v1.4: fast lane and drafts", "Drafts").

The phone sends a draft of the words after 350 ms of silence, before it confirms the send. The bridge starts the fast
lane's lean call on those words at once, in memory only: a draft is the lane's own run (bridge_lane.LaneRun) started
without a turn. Until a send adopts it, nothing it produces leaves this process: no turn, turn event, journal or
receipt row, gateway call, sink call or speech. A send whose `voice.draft` names it adopts it only when the voice
session and chat are the same, the words match with case, punctuation and whitespace ignored, the draft is under TTL
seconds old, and the chat is idle. Adopted, what it already produced is pushed through the turn's normal events at once
and the rest streams as it arrives. A draft that decided handoff (or hit a lane error) makes the send drive the agent
turn at once, with no second lean call. Every other send discards it, and runs as if it never existed.
"""
import re
import sys
import threading
import time
import unicodedata

import bridge_lane as lane
import bridge_lane_context as ctx

FEATURE = "voice_draft_v1"
TTL = 10.0            # seconds: a draft dies this long after it was opened
MAX_IN_FLIGHT = 4     # lean calls from drafts at once, bridge-wide (and one draft per voice session)
MAX_WORDS = 2000      # characters of draft words
ID = re.compile(r"vd_[0-9a-f]{16}")
PROFILE = re.compile(r"[a-z0-9][a-z0-9_-]{0,40}")
SESSION = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}")

# Wired by the bridge (install): HOME(profile) -> that bot's Hermes home, None for an unknown bot; BUSY(profile, sid)
# -> whether this bridge runs a turn in the chat; SCOPED(profile, sid) -> whether a send there would be a project or
# persona turn (the lane's deterministic agent case). Unwired, drafts are off.
HOME = None
BUSY = None
SCOPED = None


class DraftError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def fold(text):
    """The words with case, punctuation and whitespace ignored (NFKC first, so curly quotes and full-width forms fold
    the same way). "Hey, what's up?" and "hey whats up" are the same words; so are "a part" and "apart"."""
    return "".join(ch for ch in unicodedata.normalize("NFKC", str(text)).casefold()
                   if not ch.isspace() and not unicodedata.category(ch).startswith(("P", "Z")))


def enabled(cfg=None):
    """Drafts exist only while the lane is effectively `on`: mode `on`, a lean route, and a sink that can record (the
    condition that keeps `on` from behaving as `shadow`). Otherwise the capability is absent and both routes 404."""
    try:
        cfg = cfg or lane.settings()
        return HOME is not None and cfg.mode == "on" and cfg.ready and bool(getattr(lane.SINK, "records", False))
    except Exception:
        return False


def install(home, busy, scoped):
    """The bridge's wiring (hermes_mobile_bridge). bridge_lane.begin then hands every send to `take` and `use`."""
    global HOME, BUSY, SCOPED
    HOME, BUSY, SCOPED = home, busy, scoped
    lane.DRAFTS = sys.modules[__name__]


class DraftRun(lane.LaneRun):
    """A draft's lean call: a LaneRun with no turn yet. Until `adopt`, released steps are held here, and a handoff or
    the end of the reply is only noted: nothing is pushed, recorded, spoken or driven. After `adopt` it is the turn's
    own lane run and behaves exactly as one started by the send (Stop, handoff, stall, sink)."""

    def __init__(self, draft_id, owner, voice_session, chat, words, cfg, on_end=None):
        super().__init__(None, cfg, chat, None, words=words)
        self.id, self.owner, self.voice_session = draft_id, owner, voice_session
        self.key, self.folded = (chat.profile, chat.sid), fold(words)
        self.lock = threading.RLock()  # _emit holds it around LaneRun._push, which takes it again
        self.slot = None               # no chat lean slot: a draft never makes a send's own lean call busy
        self.opened = time.monotonic()
        self.called = None             # when its lean call started (the latency row's draft_lead_ms)
        self.first_text = None         # when the lean model's first text arrived
        self.held = []                 # ("start", None) and ("text", chunk) released before adoption, in order
        self.outcome = None            # None while pending; "fast", "handoff" (the sentinel) or "error" (a lane error)
        self.label = None              # the lane error label, if any
        self.complete = False          # a fast reply that ended before adoption: answered when adopted
        self.on_end, self.ended = on_end, False

    def age(self):
        return time.monotonic() - self.opened

    def decision(self):
        """pending, fast, handoff, error, or gone (cancelled, expired, discarded)."""
        with self.lock:
            if self.turn is None and self.state == "stopped":
                return "gone"
            return self.outcome or "pending"

    # ---- the lean run's hooks (bridge_lane.LaneRun) ----
    def _deadline(self, decide_by):
        if self.called is None:
            self.called = decide_by - lane.DECISION_TIMEOUT  # _run takes decide_by as the lean call starts
        deadline = super()._deadline(decide_by)
        with self.lock:
            return deadline if self.turn is not None else min(deadline, self.opened + TTL)

    def _failed(self, model, exc):
        with self.lock:
            expired = self.turn is None and isinstance(exc, lane.LaneTimeout) and self.age() >= TTL
        if expired:
            return self._stopped()  # its own age, not the model: the lane is not paused for it
        return super()._failed(model, exc)

    def _first_text(self):
        with self.lock:
            if self.first_text is None:
                self.first_text = time.monotonic()
            if self.lat is not None:
                self.lat.mark("lane_first_text", self.first_text)

    def _emit(self, step, value):
        with self.lock:
            if self.turn is not None:
                return super()._emit(step, value)
            if self.state != "lean":
                return False
            self.held.append((step, value))
            return True

    def _handoff(self, label):
        with self.lock:
            adopted = self.turn is not None
            if not adopted and self.state == "lean":
                self.state = "agent"  # decided: the send that names it drives the agent turn itself
                self.outcome, self.label = ("handoff" if label is None else "error"), label
        if adopted:
            return super()._handoff(label)
        if self.stream is not None:
            self.stream.close()
        return False

    def _answered(self, label):
        with self.lock:
            adopted = self.turn is not None
            if not adopted and self.state == "lean":
                self.complete, self.outcome, self.label = True, "fast", label
        if adopted:
            return super()._answered(label)
        return False

    def _stopped(self):
        with self.lock:
            adopted = self.turn is not None
            if not adopted:
                self.state, self.held = "stopped", []
        if adopted:
            return super()._stopped()
        return False

    def _release(self):
        with self.lock:
            if self.ended:
                return
            self.ended = True
        if self.on_end is not None:
            try:
                self.on_end(self)
            except Exception:
                pass

    # ---- the store's and the send's side ----
    def cancel(self):
        """DELETE, a newer draft, expiry, its voice session ending, a send that does not use it, or the bridge
        stopping. The lean call is closed and what it produced is dropped. A no-op once a send adopted it."""
        with self.lock:
            if self.turn is not None:
                return False
            self.state, self.held = "stopped", []
            stream = self.stream
        if stream is not None:
            stream.close()
        self._release()
        return True

    def adopt(self, turn, chat, drive):
        """The send's turn takes the lean run over. "adopted": what it released so far is pushed to the turn now, in
        order, and the rest streams as it arrives (a reply that already ended is answered on a thread of its own).
        ("handoff", label): it decided the words need the agent. None: it is gone (or too old)."""
        with self.lock:
            if self.turn is not None or self.state == "stopped" or self.age() >= TTL:
                return None
            if self.state == "agent":
                return ("handoff", self.label)
            if self.state != "lean":
                return None
            self.turn, self.chat, self.drive = turn, chat, drive
            self.lat = getattr(turn, "latency", None)
            if self.lat is not None and self.first_text is not None:
                self.lat.mark("lane_first_text", self.first_text)
            turn.lane_run = self  # Stop finds it, as for a lean reply the send started itself
            held, self.held = self.held, []
            for step, value in held:  # under the lock: the run thread's next step waits, so no gap and no repeat
                try:
                    lane.LaneRun._emit(self, step, value)
                except Exception:
                    pass
            finish = self.complete
            if self.stream is not None and not finish:
                self.stream.wake()  # its reader drops the draft's TTL deadline at once
        if finish:
            threading.Thread(target=self._finish, daemon=True, name="voice-draft-finish").start()
        return "adopted"

    def _finish(self):
        try:
            self._answered(self.label)
        except Exception:
            self._fault()


def _valid(body):
    """The POST body: {"draft_id": "vd_<16 hex>", "profile", "session", "text"}. 400 for anything else."""
    draft_id, profile, sid, words = (body.get(key) for key in ("draft_id", "profile", "session", "text"))
    if not isinstance(draft_id, str) or not ID.fullmatch(draft_id):
        raise DraftError(400, "Invalid draft_id.")
    if not isinstance(profile, str) or not PROFILE.fullmatch(profile):
        raise DraftError(400, "Invalid profile.")
    if not isinstance(sid, str) or not SESSION.fullmatch(sid):
        raise DraftError(400, "Invalid session.")
    if not isinstance(words, str) or len(words) > MAX_WORDS or not fold(words):
        raise DraftError(400, "Invalid text.")
    return draft_id, profile, sid, words.strip()


class Store:
    """Open drafts by voice session (one each) and the drafts whose lean call is in flight (MAX_IN_FLIGHT across the
    bridge). Memory only: a bridge restart starts empty. Runs are cancelled outside the lock (their end takes it)."""

    def __init__(self):
        self.lock = threading.Lock()
        self.drafts = {}     # voice session id -> DraftRun
        self.flying = set()  # DraftRuns whose lean call has not ended

    def _ended(self, run):
        with self.lock:
            self.flying.discard(run)

    def _expired(self):
        """Under the lock: take out every draft past TTL. The caller cancels them."""
        old = [run for run in self.drafts.values() if run.age() >= TTL]
        for run in old:
            del self.drafts[run.voice_session]
            self.flying.discard(run)
        return old

    def open(self, owner, session, body):
        """POST /m/voice/sessions/<vs>/draft for `session` (a voice session this device owns). Returns the draft id
        at once: the lean call runs on its own daemon thread. Raises DraftError (400, 409, 503)."""
        draft_id, profile, sid, words = _valid(body)
        home = HOME(profile) if HOME is not None else None
        if home is None:
            raise DraftError(400, "Unknown bot.")
        if BUSY is not None and BUSY(profile, sid):
            raise DraftError(409, "This chat is still working on the last message.")
        if SCOPED is not None and SCOPED(profile, sid):
            raise DraftError(409, "Project and persona chats answer as agent turns.")
        cfg = lane.settings()
        if not lane.BACKOFF.open():
            raise DraftError(409, "The voice lane is paused.")
        if not lane.lane_model(cfg).ready():
            lane.prewarm(cfg)
            raise DraftError(409, "The voice lane is warming up.")
        run = DraftRun(draft_id, owner, session.id, ctx.Chat(profile, home, sid), words, cfg, on_end=self._ended)
        with self.lock:
            stale = self._expired()
            old = self.drafts.get(session.id)
            same = old is not None and (old.id, old.folded, old.owner) == (draft_id, run.folded, owner)
            if old is not None and not same:
                del self.drafts[session.id]  # a new draft replaces the old one
                self.flying.discard(old)
                stale.append(old)
            full = not same and len(self.flying) >= MAX_IN_FLIGHT
            if not same and not full:
                self.drafts[session.id] = run
                self.flying.add(run)
        for gone in stale:
            gone.cancel()
        if same:
            return draft_id  # a retried POST: the draft already runs
        if full:
            raise DraftError(409, "Too many drafts at once.")
        try:
            threading.Thread(target=run.run, daemon=True, name="voice-draft").start()
        except RuntimeError:
            self.cancel(owner, session.id, draft_id)
            raise DraftError(503, "Drafts are unavailable.") from None
        if session.closed:
            self.end_session(session.id)  # it ended while this one opened
        return draft_id

    def cancel(self, owner, session_id, draft_id):
        """DELETE: drops the draft if it is this device's open one. True when one was dropped."""
        with self.lock:
            run = self.drafts.get(session_id)
            if run is None or run.id != draft_id or run.owner != owner:
                return False
            del self.drafts[session_id]
            self.flying.discard(run)
        run.cancel()
        return True

    def end_session(self, session_id):
        """The voice session closed: its draft dies with it."""
        with self.lock:
            run = self.drafts.pop(session_id, None)
            self.flying.discard(run)
        if run is not None:
            run.cancel()

    def take(self, key, session_id, owner, named):
        """A send in chat `key` ((profile, sid)) from voice session `session_id` (None: not a voice send) ends every
        open draft in that chat and in that voice session. Returns the draft it named, if still open and the
        session's own, for `use`; the caller cancels it when unused. Every other one is cancelled here."""
        with self.lock:
            stale = self._expired()
            ends = [run for vs, run in self.drafts.items() if run.key == key or (session_id and vs == session_id)]
            for run in ends:
                del self.drafts[run.voice_session]
        found = None
        for run in ends:
            if found is None and named and (run.id, run.voice_session, run.owner) == (named, session_id, owner):
                found = run
            else:
                run.cancel()
        for run in stale:
            run.cancel()
        return found

    def clear(self):
        """Cancel every draft (the bridge stopping, tests)."""
        with self.lock:
            runs = list(self.drafts.values())
            self.drafts.clear()
        for run in runs:
            run.cancel()

    def snapshot(self):
        """For diagnostics and tests: (open drafts by voice session, lean calls in flight)."""
        with self.lock:
            return dict(self.drafts), len(self.flying)


STORE = Store()


def take(turn):
    """bridge_lane.begin, for every send: ends the open drafts in the send's chat and voice session, and returns the
    one it named while that is still open (for `use`; begin cancels it when it is not used). While drafts are on, a
    voice send's latency row says `draft`: none (it named none) or mismatch (until `use` says used)."""
    ref = getattr(turn, "voice_draft", None)  # (voice session id, owner, named draft id), set by bridge_voice
    session_id, owner, named = ref if isinstance(ref, tuple) and len(ref) == 3 else (None, None, None)
    named = named if isinstance(named, str) else None
    found = STORE.take((turn.profile, turn.sid), session_id, owner, named)
    lat = getattr(turn, "latency", None)
    if lat is not None and enabled():
        lat.draft_result("mismatch" if named else "none")
    return found


def lead_ms(run, lat):
    """How long before the send's request_received the draft's lean call started."""
    return max(0, round((lat.t0 - (run.called or run.opened)) * 1000))


def matches(run, turn, reason=None):
    """The contract's rule, beside what start_primary and begin already hold (same voice session; the chat idle: no
    bridge turn running, and the sink can record): same chat, the same words when folded, under TTL old, and none of
    the lane's deterministic agent cases (attachments, a project or persona turn)."""
    return (reason is None and run.key == (turn.profile, turn.sid) and run.folded == fold(turn.text)
            and run.age() < TTL)


def _journal(turn, value):
    try:
        if turn.journal is not None:
            turn.journal.lane(turn, value)
        return True
    except Exception:
        return False


def use(run, turn, chat, reason, drive):
    """bridge_lane.begin, mode `on` with a sink that can record, for the draft the send named. True: the draft answers
    the send (its lean run is adopted), or its handoff decision drove the agent turn here with no second lean call.
    False: not used; begin drops it and the send runs as if it never existed. Never raises once it drove the turn."""
    try:
        if not matches(run, turn, reason):
            return False
        turn.lane_label = "agent"  # run.started for an agent-driven spoken turn in `on`, as _start_on sets it
        if not _journal(turn, "fast"):  # as _start_on: a restart never re-drives a lean reply as an agent turn
            return False
        result = run.adopt(turn, chat, drive)
    except Exception:
        return False
    if result is None:
        _journal(turn, None)
        return False
    lat = getattr(turn, "latency", None)
    if lat is not None:
        try:
            lat.draft_result("used", lead_ms(run, lat))
        except Exception:
            pass
    if result == "adopted":
        return True
    try:
        _journal(turn, "handoff")  # a restart re-drives it, as the agent turn it now is
        lane._result(lat, "handoff", result[1])
        if lat is not None and run.first_text is not None:
            lat.mark("lane_first_text", run.first_text)
    except Exception:
        pass
    drive()
    try:  # as after any lane handoff: the agent's exchange goes into the lean history when the turn ends
        threading.Thread(target=lane._watch, args=(turn, chat), daemon=True, name="voice-draft-watch").start()
    except Exception:
        pass
    return True
