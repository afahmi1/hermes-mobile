"""Live Activity updates for a running turn, sent by this bridge with its own APNs key.

The phone starts a Live Activity when a turn starts and sends its per-activity APNs token here
(POST /m/push/activity). While iOS has the app suspended, the bridge keeps the Lock Screen and Dynamic Island current:
the step (thinking, which tool and its command), an approval or question waiting, and the outcome, which ends it.

Only the direct APNs path (HERMES_MOBILE_APNS_KEY_PATH and friends) sends these. The push relay seals every payload
for the phone's notification extension, and a Live Activity update has no extension to unseal it: its content state
would reach the relay in the clear, so the relay path does not carry them and the bridge doesn't advertise
`live_activity_v1` there.

The content state matches `AgentActivityAttributes.ContentState` in App/AgentShared/AgentSurfaces.swift. ActivityKit
decodes it with Foundation's default date strategy, so dates go as seconds since 2001-01-01, not the Unix epoch.
"""
import json
import re
import threading

FEATURE = "live_activity_v1"
# Foundation's reference date (2001-01-01T00:00:00Z) as a Unix time.
APPLE_EPOCH = 978307200
ACTIVITY_RE = re.compile(r"[A-Za-z0-9-]{1,64}")
# How long a registered activity can be updated. iOS ends a Live Activity after 8 hours on its own.
ACTIVITY_TTL = 8 * 3600
# Routine step changes go at most this often; phase changes (an approval, the outcome) go at once.
MIN_INTERVAL = 5.0
# The Lock Screen reads "Not updated" when a working activity hears nothing for this long.
STALE_AFTER = 10 * 60
DETAIL_LIMIT = 80
TITLE_LIMIT = 60
EVENTS = ("run.started", "status", "reasoning.delta", "tool.started", "tool.completed", "subagent",
          "approval.request", "approval.resolved", "clarify.request", "clarify.resolved",
          "run.completed", "run.failed", "run.cancelled")
FINAL = ("done", "failed", "stopped")


def one_line(text, limit):
    """First non-empty line, whitespace collapsed, cut at `limit` with an ellipsis. None when empty."""
    if not isinstance(text, str):
        return None
    for line in text.splitlines():
        line = " ".join(line.split())
        if line:
            return line if len(line) <= limit else line[:max(1, limit - 1)].rstrip() + "…"
    return None


def tool_title(raw):
    """`web_search` -> "Web search", `browser.navigate` -> "Browser navigate" (AgentActivityMapper.toolTitle)."""
    words = " ".join(re.sub(r"[_.\-]", " ", raw or "").split())
    return one_line(words[:1].upper() + words[1:], TITLE_LIMIT) if words else "Tool"


def apple_time(unix):
    return round(float(unix) - APPLE_EPOCH, 3)


def step(kind, title, detail=None):
    out = {"kind": kind, "title": title}
    if detail:
        out["detail"] = detail
    return out


class Entry:
    """One registered activity: where to send, and what it shows now."""

    def __init__(self, device, token, env, topic, activity, profile, session, registered):
        self.device, self.token, self.env, self.topic = device, token, env, topic
        self.activity, self.profile, self.session = activity, profile, session
        self.registered = registered
        self.state = None  # last content state sent
        self.pending = None  # a coalesced state waiting for MIN_INTERVAL
        self.sent_at = 0.0
        self.tools = []  # names of tools running now
        self.timer = None


class LiveActivities:
    """`pusher` is the bridge's bridge_push.Pusher: its config, JWT, transport, clock and chat titles are reused."""

    def __init__(self, pusher, timer=threading.Timer, min_interval=MIN_INTERVAL):
        self.pusher = pusher
        self.timer = timer
        self.min_interval = min_interval
        self.lock = threading.Lock()
        self.entries = {}  # (device, activity) -> Entry

    # Registration.

    def direct(self):
        """The direct APNs key is configured (not the relay, not nothing)."""
        from bridge_push import Config
        return isinstance(self.pusher.config(), Config)

    def register(self, device, token, env, topic, activity, profile, session):
        """Remember an activity's token. Returns whether this bridge will send to it."""
        if not self.direct():
            return False
        now = self.pusher.clock()
        with self.lock:
            self._prune(now)
            key = (device, activity)
            old = self.entries.get(key)
            entry = Entry(device, token, env, topic, activity, profile, session, now)
            if old is not None and old.profile == profile:
                entry.state, entry.sent_at, entry.tools = old.state, old.sent_at, old.tools
                if old.timer is not None:
                    old.timer.cancel()
            # One activity per chat on a phone: a newer one replaces the old registration.
            for other in [k for k, e in self.entries.items()
                          if e.device == device and k != key and e.profile == profile and session
                          and e.session == session]:
                self._drop(other)
            self.entries[key] = entry
        return True

    def forget_device(self, device):
        with self.lock:
            for key in [k for k in self.entries if k[0] == device]:
                self._drop(key)

    def _drop(self, key):
        entry = self.entries.pop(key, None)
        if entry is not None and entry.timer is not None:
            entry.timer.cancel()

    def _prune(self, now):
        for key in [k for k, e in self.entries.items() if now - e.registered > ACTIVITY_TTL]:
            self._drop(key)

    def _matching(self, turn):
        sids = {s for s in (getattr(turn, "sid", None), getattr(turn, "canonical_sid", None)) if s}
        return [e for e in self.entries.values() if e.profile == turn.profile and e.session in sids]

    # Turn events (bridge_turns.ACTIVITY_HOOK, on the hook thread: never on the turn loop).

    def on_event(self, turn, name, fields):
        if name not in EVENTS or not self.entries:
            return
        now = self.pusher.clock()
        with self.lock:
            self._prune(now)
            targets = self._matching(turn)
            if not targets:
                return
            title = self._title(turn)
            due = []
            for entry in targets:
                state = self.next_state(entry, turn, name, fields, title, now)
                if state is None or state == entry.state:
                    continue
                phase_changed = entry.state is None or state["phase"] != entry.state["phase"]
                if phase_changed or now - entry.sent_at >= self.min_interval:
                    due.append((entry, state, phase_changed))
                else:
                    entry.pending = state
                    if entry.timer is None:
                        wait = self.min_interval - (now - entry.sent_at)
                        entry.timer = self.timer(max(0.0, wait), self.flush, args=(entry.device, entry.activity))
                        entry.timer.daemon = True
                        entry.timer.start()
        for entry, state, urgent in due:
            self._deliver(entry, state, urgent)

    def flush(self, device, activity):
        with self.lock:
            entry = self.entries.get((device, activity))
            if entry is None:
                return
            entry.timer = None
            state, entry.pending = entry.pending, None
        if state is not None and state != entry.state:
            self._deliver(entry, state, False)

    def _title(self, turn):
        try:
            title = self.pusher._title(turn.profile, turn.sid)
        except Exception:
            title = None
        return one_line(title or "", TITLE_LIMIT) or "New chat"

    @staticmethod
    def next_state(entry, turn, name, fields, title, now):
        """The content state after one turn event, or None when the event changes nothing shown."""
        prev = entry.pending or entry.state
        started = apple_time(getattr(turn, "started", None) or now)
        base = {"title": title, "session": entry.session or turn.sid, "startedAt": started}

        def make(phase, st, approval=None):
            out = {**base, "phase": phase, "step": st}
            if phase in FINAL:
                out["endedAt"] = max(apple_time(now), started)
            if approval:
                out["approval"] = approval
            return out

        if name == "run.completed":
            return make("done", step("reply", "Reply ready"))
        if name == "run.failed":
            return make("failed", step("error", "Failed", one_line(str(fields.get("error") or ""), DETAIL_LIMIT)))
        if name == "run.cancelled":
            return make("stopped", step("stopped", "Stopped"))
        if prev is not None and prev["phase"] in FINAL:
            return None  # the outcome is final; late events don't reopen it
        if name == "approval.request":
            summary = (one_line(fields.get("description") or "", DETAIL_LIMIT)
                       or one_line(fields.get("command") or "", DETAIL_LIMIT) or "Hermes wants to run a command.")
            approval = {"requestId": str(fields.get("request_id") or ""), "runId": turn.id, "summary": summary,
                        "canApproveOnce": "once" in (fields.get("choices") or ["once", "deny"])}
            if isinstance(fields.get("execution_generation"), int):
                approval["generation"] = fields["execution_generation"]
            return make("approval", step("waiting", "Needs your approval", summary), approval)
        if name == "clarify.request":
            return make("question", step("waiting", "Hermes has a question"))
        if name == "tool.started":
            tool = str(fields.get("tool_name") or "tool")
            entry.tools.append(tool)
            return make("working", step("tool", tool_title(tool), one_line(fields.get("preview") or "", DETAIL_LIMIT)))
        if name == "tool.completed":
            tool = str(fields.get("tool_name") or "")
            if tool in entry.tools:
                entry.tools.remove(tool)
            elif entry.tools:
                entry.tools.pop()
            if entry.tools:
                return make("working", step("tool", tool_title(entry.tools[-1])))
            return make("working", step("thinking", "Thinking"))
        if name in ("approval.resolved", "clarify.resolved"):
            return make("working", step("thinking", "Working"))
        if prev is not None and prev["phase"] in ("approval", "question"):
            return None  # still waiting on the person: a status line doesn't replace the request
        if name == "subagent":
            label = one_line(str(fields.get("title") or "Background task"), DETAIL_LIMIT)
            if fields.get("state") == "done":
                return make("working", step("thinking", "Background task finished", label))
            return make("working", step("waiting", "Waiting", label))
        if name == "status":
            text = (fields.get("text") or "").strip().rstrip("….")
            if text and text not in ("Thinking", "Working"):
                return make("working", step("thinking", one_line(text, TITLE_LIMIT) or "Thinking"))
            return make("working", step("thinking", "Thinking"))
        if name in ("reasoning.delta", "run.started"):
            if prev is not None and prev["step"]["kind"] == "tool" and entry.tools:
                return None
            return make("working", step("thinking", "Thinking"))
        return None

    # APNs.

    def payload(self, state, now):
        final = state["phase"] in FINAL
        aps = {"timestamp": int(now), "event": "end" if final else "update", "content-state": state}
        if final:
            aps["dismissal-date"] = int(now + 4 * 3600)
        else:
            aps["stale-date"] = int(now + STALE_AFTER)
            aps["relevance-score"] = 100 if state["phase"] in ("approval", "question") else 50
        if state["phase"] in ("approval", "question"):
            aps["alert"] = {"title": state["title"], "body": state["step"]["title"]}
        return {"aps": aps}

    def _deliver(self, entry, state, urgent):
        from bridge_push import Config, HOSTS, TOPIC_REASONS
        config = self.pusher.config()
        if not isinstance(config, Config):
            return 0, "not direct"
        now = self.pusher.clock()
        with self.lock:
            entry.state = state
            entry.sent_at = now
            entry.pending = None
        body = json.dumps(self.payload(state, now), separators=(",", ":"), ensure_ascii=False)
        topic = (entry.topic or config.topic) + ".push-type.liveactivity"
        env = entry.env if entry.env in HOSTS else "production"
        headers = {"authorization": "bearer " + self.pusher._bearer(config), "apns-topic": topic,
                   "apns-push-type": "liveactivity", "apns-priority": "10" if urgent else "5",
                   "apns-expiration": str(int(now + (STALE_AFTER if state["phase"] not in FINAL else 3600))),
                   "content-type": "application/json"}
        try:
            status, reason = self.pusher.send(config.url(env, entry.token), headers, body)
        except Exception as exc:
            self.pusher.log("live activity push failed: %s" % type(exc).__name__)
            return 0, "transport"
        if status in (400, 410) and reason in ("BadDeviceToken", "Unregistered", "ExpiredToken"):
            with self.lock:
                self._drop((entry.device, entry.activity))
        elif reason in TOPIC_REASONS:
            self.pusher.log("APNs refused the Live Activity topic: %s" % reason)
        if state["phase"] in FINAL:
            with self.lock:
                self._drop((entry.device, entry.activity))
        return status, reason


def valid_registration(d):
    """(token, env, topic, activity, profile, session) from a POST /m/push/activity body, or None."""
    from bridge_push import TOKEN_RE, HOSTS, TOPIC_RE, PROFILE_RE, SESSION_RE
    if not isinstance(d, dict):
        return None
    token, env, topic = d.get("token"), d.get("environment"), d.get("topic")
    activity, profile, session = d.get("activity"), d.get("profile"), d.get("session")
    if (not isinstance(token, str) or not TOKEN_RE.fullmatch(token) or not isinstance(env, str) or env not in HOSTS
            or (topic is not None and (not isinstance(topic, str) or not TOPIC_RE.fullmatch(topic)))
            or not isinstance(activity, str) or not ACTIVITY_RE.fullmatch(activity)
            or not isinstance(profile, str) or not PROFILE_RE.fullmatch(profile)
            or (session is not None and (not isinstance(session, str) or not SESSION_RE.fullmatch(session)))):
        return None
    return token, env, topic, activity, profile, session


_SHARED = {}


def shared(pusher):
    """One registry per Pusher."""
    key = id(pusher)
    found = _SHARED.get(key)
    if found is None or found.pusher is not pusher:
        found = _SHARED[key] = LiveActivities(pusher)
    return found

