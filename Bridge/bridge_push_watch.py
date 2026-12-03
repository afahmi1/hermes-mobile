"""Announces every Hermes turn that finishes, wherever it started, by reading each bot's state.db.

The bridge sees the turns it runs for a phone as they happen (bridge_turns -> bridge_push.Pusher.notify). Every
other turn (the desktop app, T3, the CLI, a cron job, a background process or a subagent reporting back to its
chat) only shows up in Hermes's own database, so this polls it, read-only, every couple of seconds:

- A turn holds a row in `session_turn_leases` while it runs. When the lease goes away (or expires, when the
  process died), the turn is over: its last assistant text is the reply, or the failure Hermes wrote.
- A final-looking assistant row (finish_reason stop or verification_required) in a chat with no lease is
  announced after a short quiet spell, which covers turns too quick to be seen holding a lease and Hermes
  builds without the lease table. `verification_required` also appears mid-turn, which is why a held lease
  always wins over a final-looking row.
- Background work reports back as a user row of display_kind `process_complete` or `async_delegation_complete`
  that starts a new turn. That turn's reply is announced as a finished long task (the "tasks" category).
- A reply that is only Hermes's "say nothing" marker (`[SILENT]`, `NO_REPLY`, see bridge_silence) is not
  announced: a background job checking in with no news is not news.
- Replies in subagent, tool and messaging-platform sessions are not announced: a subagent reports into its
  parent chat, and Telegram, Discord or iMessage already told the person.
- A person writing in a chat (anywhere) means they have read it, so it stops counting toward the badge.

Turns the bridge runs itself are left to Pusher.notify (Pusher.claimed), so nothing is announced twice. The read
position per bot is kept in STATE_DIR/push/watch.json, so a bridge restart neither repeats old notifications nor
loses ones that finished while it was down (up to CATCH_UP seconds old).
"""
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import threading
import time

import bridge_push
import bridge_silence

FINAL_REASONS = ("stop", "verification_required", "end_turn", "length")
# Sessions whose replies are someone else's to announce.
QUIET_SOURCES = {"subagent", "tool", "oneshot", "telegram", "discord", "slack", "whatsapp", "signal", "bluebubbles",
                 "imessage", "email", "sms", "matrix", "mattermost", "feishu", "dingtalk", "wecom", "homeassistant"}
TASK_SOURCES = {"cron"}
TASK_KINDS = {"process_complete", "async_delegation_complete"}
# What Hermes writes when a turn dies (besides display_kind == "failed_turn"). Other rows without a finish_reason
# are ordinary replies.
FAILURE_MARKERS = ("This turn did not complete", "Gateway shutting down", "Your request was not processed",
                   "this turn was interrupted", "Operation interrupted:")
READ_KINDS = {None, "", "steer"}  # user rows a person typed (the rest are Hermes talking to itself)
QUIET = 4.0  # seconds a final-looking row must stand, with no lease, before it counts as the end of a turn
TASK_WAIT = 120.0  # a background result with no reply after this long is announced on its own
CATCH_UP = 10 * 60  # after a restart, rows older than this are skipped instead of announced late
BATCH = 500


def _is_delegate(model_config):
    """Delegated subagent sessions can carry source cli/desktop/tui; model_config marks them with _delegate_from."""
    if not model_config or "_delegate_from" not in model_config:
        return False
    try:
        data = json.loads(model_config)
        return isinstance(data, dict) and data.get("_delegate_from") is not None
    except ValueError:
        return False


def _connect(home):
    path = Path(home) / "state.db"
    if not path.is_file():
        return None
    con = sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.5)
    con.row_factory = sqlite3.Row
    return con


class Lineage:
    """Read-only chat identity from one bot's state.db: the session a lineage starts at (stable across
    compression, so unread state and "is it on screen" compare correctly) and a title to show."""

    def __init__(self, homes):
        self.homes = homes  # callable: {profile: home}
        self.lock = threading.Lock()
        self.cache = {}  # (profile, session) -> (root, title, at)

    def _rows(self, profile, sql, params):
        home = self.homes().get(profile)
        if home is None:
            return []
        try:
            con = _connect(home)
            if con is None:
                return []
            with closing(con):
                return [dict(r) for r in con.execute(sql, params)]
        except sqlite3.Error:
            return []

    def _session(self, profile, sid):
        rows = self._rows(profile, "SELECT id, parent_session_id, end_reason, source, title FROM sessions WHERE id=?",
                          (sid,))
        return rows[0] if rows else None

    def _lookup(self, profile, session):
        now = time.monotonic()
        with self.lock:
            hit = self.cache.get((profile, session))
            if hit and now - hit[2] < 60:
                return hit[:2]
        row, root, seen = self._session(profile, session), session, set()
        title = (row or {}).get("title")
        while row and row["id"] not in seen:
            seen.add(row["id"])
            root = row["id"]
            title = title or row.get("title")
            parent = self._session(profile, row.get("parent_session_id")) if row.get("parent_session_id") else None
            if not parent or parent.get("end_reason") != "compression":
                break
            row = parent
        if not title:
            first = self._rows(profile, "SELECT substr(content, 1, 300) AS content FROM messages WHERE session_id=? "
                                        "AND role='user' AND length(trim(content)) > 0 ORDER BY id LIMIT 1", (root,))
            title = bridge_push.short(first[0]["content"], 60) if first else None
        if not seen:
            return root, title  # a live segment may not have been committed to SQLite yet
        with self.lock:
            if len(self.cache) > 2000:
                self.cache.clear()
            self.cache[(profile, session)] = (root, title, now)
        return root, title

    def root(self, profile, session):
        return self._lookup(profile, session)[0]

    def title(self, profile, session):
        return self._lookup(profile, session)[1]


class Watcher:
    """`homes()` gives {profile: home}; `pusher` is the bridge_push.Pusher that announces. Call `tick()` (the
    bridge's thread does, every `interval` seconds); tests call it directly with a fake clock."""

    def __init__(self, pusher, homes, lineage=None, state=None, clock=time.time, interval=2.0,
                 log=lambda message: None):
        self.pusher, self.homes, self.clock, self.interval, self.log = pusher, homes, clock, interval, log
        self.lineage = lineage or Lineage(homes)
        self.state = Path(state) if state else None
        self.cursors = self._load()  # profile -> {"mid": last message id read}
        self.leases = {}  # profile -> {conversation id: acquired at}
        self.pending = {}  # (profile, chat key) -> final-looking row waiting for its turn to end
        self.asked_at = {}  # (profile, chat key) -> timestamp of an unanswered human send
        self.tasks = {}  # (profile, chat key) -> (when a background result arrived, session, message id)
        # The newest assistant text in each chat, whatever its finish_reason: what a turn whose lease ends with
        # nothing final-looking said last (a turn can end on a tool-call message or a row with no reason).
        self.last_text = {}
        self.stopping = threading.Event()

    def _load(self):
        try:
            data = json.loads(self.state.read_text()) if self.state else {}
        except (OSError, ValueError):
            data = {}
        return {k: v for k, v in data.items() if isinstance(v, dict) and isinstance(v.get("mid"), int)} \
            if isinstance(data, dict) else {}

    def _save(self):
        if not self.state:
            return
        try:
            self.state.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            tmp = self.state.with_name(self.state.name + ".tmp")
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump(self.cursors, f)
            os.replace(tmp, self.state)
        except OSError:
            pass

    def start(self):
        threading.Thread(target=self._run, daemon=True, name="push-watch").start()

    def _run(self):
        while not self.stopping.wait(self.interval):
            self.tick()

    def tick(self):
        """One pass over every bot. Never raises."""
        moved = False
        try:
            self.pusher.resume_pending()
            homes = self.homes()
        except Exception as exc:
            self.log("push watch: %s" % type(exc).__name__)
            return
        for profile, home in sorted(homes.items()):
            try:
                moved |= self._scan(profile, home)
            except sqlite3.Error:
                pass  # busy or mid-migration: next tick
            except Exception as exc:
                self.log("push watch: %s on %s" % (type(exc).__name__, profile))
        if moved:
            self._save()

    def _key(self, profile, session):
        return bridge_push.chat_key(profile, self.lineage.root(profile, session))

    def _scan(self, profile, home):
        con = _connect(home)
        if con is None:
            return False
        now = self.clock()
        with closing(con):
            try:
                leases = {r["conversation_id"]: r["acquired_at"] for r in con.execute(
                    "SELECT conversation_id, acquired_at FROM session_turn_leases WHERE expires_at > ?", (now,))}
            except sqlite3.OperationalError:
                leases = None  # a Hermes without turn leases: the quiet spell alone decides
            cursor = self.cursors.get(profile)
            top = con.execute("SELECT COALESCE(MAX(id), 0) FROM messages").fetchone()[0]
            if cursor is None:  # first sight of this bot: start from now, never announce history
                self.cursors[profile] = {"mid": top}
                self.leases[profile] = leases or {}
                return True
            if cursor["mid"] > top:  # state.db was reset or replaced: never stay stuck above MAX(id)
                cursor = {"mid": top}
                for holds in (self.pending, self.tasks, self.last_text, self.asked_at):
                    for key in list(holds):
                        if key[0] == profile:
                            del holds[key]
                self.leases.pop(profile, None)
            m_cols = {r[1] for r in con.execute("PRAGMA table_info(messages)")}
            s_cols = {r[1] for r in con.execute("PRAGMA table_info(sessions)")}
            active_expr = "COALESCE(m.active, 1) AS active" if "active" in m_cols else "1 AS active"
            comp_expr = "COALESCE(m._compressed_summary, 0) AS compressed_summary" if "_compressed_summary" in m_cols else "0 AS compressed_summary"
            hidden_expr = "COALESCE(s.hidden, 0) AS session_hidden" if "hidden" in s_cols else "0 AS session_hidden"
            if "archived" in s_cols:  # an archived chat is put away: it doesn't notify either
                hidden_expr = hidden_expr.replace("COALESCE(s.hidden, 0)", "COALESCE(s.hidden, 0) + COALESCE(s.archived, 0)") \
                    if "hidden" in s_cols else "COALESCE(s.archived, 0) AS session_hidden"
            mcfg_expr = "s.model_config AS model_config" if "model_config" in s_cols else "NULL AS model_config"
            select = ("SELECT m.id, m.session_id, m.role, m.content, m.finish_reason, m.timestamp, "
                      "m.display_kind, s.source, %s, %s, %s, %s FROM messages m "
                      "JOIN sessions s ON s.id = m.session_id WHERE " %
                      (active_expr, comp_expr, hidden_expr, mcfg_expr))
            before = self.leases.get(profile)
            if before is None:
                before = cursor.get("leases", {})
                for chat, at in cursor.get("asked", {}).items():
                    self.asked_at[(profile, chat)] = at
                # Only restore unsettled rows. Re-read them from Hermes so the checkpoint contains no chat text.
                for mid, fallback in cursor.get("waiting", []):
                    row = con.execute(select + "m.id=?", (mid,)).fetchone()
                    if row is not None:
                        self._row(profile, dict(row), now, set())
                        if fallback:
                            self.pending.pop((profile, self._key(profile, row["session_id"])), None)
            rows = [dict(r) for r in con.execute(select + "m.id > ? ORDER BY m.id LIMIT ?", (cursor["mid"], BATCH))]
        current = leases if leases is not None else {}
        self.leases[profile] = current
        before_keys = {self._key(profile, conv) for conv in before}
        ended = {self._key(profile, conv) for conv in set(before) - set(current)}
        running = {self._key(profile, conv): at for conv, at in current.items()}
        for row in rows:
            self._row(profile, row, now, before_keys, running)
        self._settle(profile, now, ended, running, before)
        waiting = [[hold["row"]["id"], False] for (p, chat), hold in self.pending.items() if p == profile]
        waiting.extend([mid, False] for (p, chat), (_, _, mid) in self.tasks.items() if p == profile)
        for key, last in list(self.last_text.items()):
            p, chat = key
            if p != profile or key in self.pending:
                continue
            if chat in running:
                waiting.append([last["row"]["id"], True])
            else:
                del self.last_text[key]
        checkpoint = {"mid": rows[-1]["id"] if rows else cursor["mid"]}
        asked = {chat: at for (p, chat), at in self.asked_at.items() if p == profile}
        if asked:
            checkpoint["asked"] = asked
        if waiting:
            checkpoint["waiting"] = sorted(waiting)
        if current:
            checkpoint["leases"] = current
        changed = checkpoint != self.cursors[profile]
        self.cursors[profile] = checkpoint
        return changed

    def _row(self, profile, row, now, before_keys, running=None):
        source = (row.get("source") or "").removeprefix("gateway:")
        if source in QUIET_SOURCES or row.get("session_hidden") or _is_delegate(row.get("model_config")):
            return
        if not row.get("active", 1) or row.get("compressed_summary"):
            return
        chat = self._key(profile, row["session_id"])
        # When Hermes wrote it: quiet spells count from there, not from whenever this tick happened to look.
        at = min(now, row.get("timestamp") or now)
        stale = now - at > CATCH_UP
        text = (row.get("content") or "").strip()
        if row["role"] == "user":
            kind = row.get("display_kind")
            if kind in TASK_KINDS and not stale and chat not in before_keys:
                # A result that starts a turn of its own (even if its lease is already held on this tick).
                # One that lands while an earlier turn is already running stays part of that turn.
                self.tasks[(profile, chat)] = (at, row["session_id"], row["id"])
            elif kind in READ_KINDS and text:
                key = (profile, chat)
                # A second send can be written before we poll the first finished reply. Retire the
                # first turn before replacing its candidate. A steer is not a new turn boundary.
                hold = self.pending.get(key)
                if kind != "steer" and hold:
                    previous = hold["row"]
                    written = previous.get("timestamp") or now
                    live_since = (running or {}).get(chat)
                    if ((hold["failed"] or previous.get("finish_reason") in FINAL_REASONS)
                            and (live_since is None or written < live_since)
                            and not self.pusher.claimed(profile, chat, written)):
                        self._announce(profile, chat, previous, hold, None, self.tasks.pop(key, None) is not None)
                if not stale and source not in TASK_SOURCES:
                    self.asked_at[key] = at
                if kind != "steer":
                    self.tasks.pop(key, None)  # a fresh human request starts its own turn
                self.pusher.devices.mark_read(chat)  # the person wrote here: they have seen it
                self.pusher.heard(chat)  # and the reply they are now waiting for must make a sound
                self.pending.pop(key, None)
                self.last_text.pop(key, None)
            return
        if row["role"] == "tool":
            # The turn is still working: an earlier final-looking row was not its last word.
            self.pending.pop((profile, chat), None)
            return
        if row["role"] != "assistant" or stale or row.get("display_kind") == "hidden":
            return
        reason = row.get("finish_reason")
        if text:
            self.last_text[(profile, chat)] = {"row": row, "source": source}
        if not text:
            if reason == "tool_calls":
                self.pending.pop((profile, chat), None)
            return
        failed = row.get("display_kind") == "failed_turn" or (
            reason is None and any(marker in text for marker in FAILURE_MARKERS))
        if not failed and reason is not None and reason not in FINAL_REASONS:
            self.pending.pop((profile, chat), None)  # tool_calls with text: still going
            return
        self.pending[(profile, chat)] = {"row": row, "seen": now, "last_activity": at, "failed": failed,
                                         "source": source}

    def _settle(self, profile, now, ended, running, before):
        for chat in ended:
            last = self.last_text.get((profile, chat))
            if (profile, chat) in self.pending or not last:
                continue
            started = next((at for conv, at in before.items() if self._key(profile, conv) == chat), None)
            written = last["row"].get("timestamp") or now
            if started is not None and written >= started - 1:
                # The lease ended and nothing final-looking came after the last words: those were the reply.
                text = (last["row"].get("content") or "").strip()
                failed = any(marker in text for marker in FAILURE_MARKERS)
                self.pending[(profile, chat)] = {"row": last["row"], "seen": now, "last_activity": written,
                                                 "failed": failed, "source": last["source"]}
        for (p, chat), hold in list(self.pending.items()):
            if p != profile or chat in running:
                continue  # its turn still holds the lease: keep the newest final-looking row and wait
            if chat not in ended and now - hold["last_activity"] < QUIET:
                continue
            row = hold["row"]
            if self.pusher.claimed(profile, chat, row.get("timestamp") or now):
                self.asked_at.pop((profile, chat), None)
                self.tasks.pop((profile, chat), None)
                self.pending.pop((p, chat), None)
                self.last_text.pop((p, chat), None)
                continue  # a turn this bridge ran: announced already by Pusher.notify
            started = next((at for conv, at in before.items() if self._key(profile, conv) == chat), None)
            task = self.tasks.get((profile, chat))
            finished = now if chat in ended else min(now, row.get("timestamp") or now)
            worked = max(0, int(finished - started)) if started else None
            self._announce(profile, chat, row, hold, worked, task is not None)
            self.pending.pop((p, chat), None)
            self.last_text.pop((p, chat), None)
            self.tasks.pop((p, chat), None)
        for (p, chat), (at, session, mid) in list(self.tasks.items()):
            if p == profile and chat not in running and now - at >= TASK_WAIT:
                del self.tasks[(p, chat)]  # the result started no reply: say it finished, on its own
                self.pusher.announce_soon(self._alert("task", profile, session, chat, None, "bg:%d" % mid))

    def _announce(self, profile, chat, row, hold, worked, task):
        source = hold["source"]
        kind = "failure" if hold["failed"] else "task" if task or source in TASK_SOURCES else "reply"
        alert = self._alert(kind, profile, row["session_id"], chat, row.get("content"), "msg:%d" % row["id"],
                            worked, origin=source or "hermes")
        if kind != "task":
            alert.asked_at = self.asked_at.get((profile, chat))
        self.pusher.announce_soon(alert)
        if kind != "task":
            self.asked_at.pop((profile, chat), None)

    def _alert(self, kind, profile, session, chat, text, key, worked=None, origin="hermes"):
        bot = self.pusher._bot(profile)
        title = self.lineage.title(profile, session) or bot
        return bridge_push.Alert(kind, profile, session, chat, title, bridge_push.subtitle_for(kind, bot, worked),
                                 bridge_push.first_line(text) or bridge_push.FALLBACK[kind], key, origin,
                                 silent=kind in ("reply", "task") and bridge_silence.is_silent(
                                     text, autonomous=kind == "task" or origin in TASK_SOURCES))
