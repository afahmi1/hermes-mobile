"""Read-only chat identity and model metadata shared by the dashboard and phone bridge."""
from __future__ import annotations

import ctypes
import json
import os
import sqlite3
import sys
import weakref
from datetime import datetime, timezone
from pathlib import Path


_SOURCE_LABELS = {
    "local": "Desktop", "desktop": "Desktop", "gui": "Desktop",
    "tui": "CLI", "cli": "CLI", "oneshot": "CLI",
    "bluebubbles": "iMessage", "imessage": "iMessage", "api_server": "API",
    "hermes_browser": "Browser", "web": "Browser", "phone": "Phone",
    "cron": "Cron", "subagent": "Subagent",
}

# The sources Hermes gives the session of a `hermes chat` process: a terminal chat, a one-shot run, a tool's run.
_COMMAND_LINE = ("cli", "oneshot", "tool")
# Seconds a run may take to open its session. Well under one as a rule, but a run that meets a restarting gateway
# waits for it, for up to about half an hour.
_OPENS_WITHIN = 1900


def source_label(source):
    key = (source or "").removeprefix("gateway:")
    if not key or key == "gateway":
        return None
    return _SOURCE_LABELS.get(key, key.replace("_", " ").replace("-", " ").title())


def _text(value):
    return value.strip() if isinstance(value, str) and value.strip() else None


def _mapping(value):
    return value if isinstance(value, dict) else {}


def title_snippet(value, length=88):
    text = " ".join((value or "").split())
    return (text[:length - 1].rstrip() + "…" if len(text) > length else text) or None


def one_shot_title(prompt, folder):
    """What a one-shot run was asked to do: the first line of its prompt, else the folder it runs in.

    A deepwork prompt is a standing header, a `---` line, then the brief. A brief can open with a section on how to
    work (`## ...`) that every run shares, so its own `# ` heading is the better line when it has one."""
    lines = [line.strip() for line in (prompt or "").strip().splitlines()]
    if lines and lines[0] == "# Deepwork run":
        lines = lines[lines.index("---") + 1:] if "---" in lines else []
    first = next(filter(None, lines), "")
    if first.startswith("##"):
        first = next((line for line in lines if line.startswith("# ")), first)
    return title_snippet(first.lstrip("#")) or title_snippet(Path(folder or "").name)


def process_folder(pid):
    """The folder a running process works in, or None where the system does not say (Windows, someone else's)."""
    try:
        if sys.platform != "darwin":
            return os.readlink("/proc/%d/cwd" % int(pid))
        # proc_pidinfo's PROC_PIDVNODEPATHINFO: 152 bytes about the working folder, its path (1024), then the
        # same again for the root folder.
        info = ctypes.create_string_buffer(2352)
        size = ctypes.CDLL(None).proc_pidinfo(int(pid), 9, ctypes.c_uint64(0), info, len(info))
        return os.fsdecode(info.raw[152:1176].split(b"\0", 1)[0]) or None if size == len(info) else None
    except (AttributeError, OSError, TypeError, ValueError):
        return None


class AgentSessions:
    """Resolve only the indexed sessions needed for the active rows; never open a writable DB."""

    def __init__(self, home: Path, default_model=None, default_provider=None):
        self.db = home / "state.db"
        self.defaults = (default_model, default_provider)
        self._by_id = {}
        self._con = None

    def query(self, sql, params):
        try:
            if self._con is None:
                if not self.db.is_file():
                    return []
                # Kept for this object's life, one status poll: opening a store reads its whole schema, which
                # costs far more than any query here.
                self._con = sqlite3.connect(self.db.resolve().as_uri() + "?mode=ro", uri=True, timeout=2)
                self._con.row_factory = sqlite3.Row
                weakref.finalize(self, self._con.close)
            return [dict(row) for row in self._con.execute(sql, params)]
        except sqlite3.Error:
            # Optional tables/fields may not exist on older Hermes builds.
            return []

    def by_id(self, sid):
        if not sid:
            return {}
        if sid not in self._by_id:
            self._by_id[sid] = next(iter(self.query("SELECT * FROM sessions WHERE id=?", (sid,))), {})
        return self._by_id[sid]

    def _ancestry(self, row, skip_workers=False):
        """Skip nested workers to find their chat, then follow only compression (not forks or resets)."""
        chain, seen = [], set()
        while row and row["id"] not in seen:
            seen.add(row["id"])
            parent = self.by_id(row.get("parent_session_id"))
            if not skip_workers or row.get("source") != "subagent":
                chain.append(row)
                if parent.get("end_reason") != "compression" or parent.get("source") == "subagent":
                    break
            row = parent
        return chain

    def _resolve(self, sid, metadata):
        # Desktop leases can carry a logical route in session_id and a different live/storage ID.
        # Gateway leases carry the route key in both fields; chat_id is only used as an exact ID.
        keys = tuple(dict.fromkeys(k for k in (_text(metadata.get("live_session_id")), _text(sid)) if k))
        row = next((row for key in keys if (row := self.by_id(key))), {})
        if not row:
            for key in keys:
                row = next(iter(self.query("SELECT * FROM sessions WHERE session_key=? "
                                           "ORDER BY ended_at IS NOT NULL, started_at DESC LIMIT 1", (key,))), {})
                if row:
                    break
        if not row:
            row = self.by_id(_text(metadata.get("chat_id")))
        # A handle can still name the last segment while a turn runs in its compression successor.
        seen = set()
        while row.get("end_reason") == "compression" and row["id"] not in seen:
            seen.add(row["id"])
            children = self.query("SELECT * FROM sessions WHERE parent_session_id=? AND source IS ? "
                                  "ORDER BY ended_at IS NOT NULL, started_at DESC LIMIT 1",
                                  (row["id"], row.get("source")))
            if not children or children[0]["id"] in seen:
                break
            row = children[0]
        return row

    def _command_line_sessions(self, leases):
        """{position in `leases`: session ID} for the `hermes chat` processes whose lease names no stored session.

        Such a process takes its lease under an ID it makes up. The gateway then opens the real session under
        another one, and nothing writes that back to the lease. The two still share the folder the process runs
        in, and the session opens right after the lease. The newest lease picks first and a session is given out
        once, so runs started together in one folder show once each. A closed session is somebody else's: this
        process is still running."""
        found, taken, unnamed = {}, set(), []
        for i, lease in enumerate(leases):
            if lease.get("surface") != "cli":
                continue
            if row := self._resolve(lease.get("session_id"), _mapping(lease.get("metadata"))):
                taken.add(row["id"])
            elif isinstance(lease.get("started_at"), (int, float)):
                unnamed.append((lease["started_at"], i))
        for start, i in sorted(unnamed, reverse=True):
            folder = process_folder(leases[i].get("pid"))
            for row in self.query("SELECT id FROM sessions WHERE source IN (?,?,?) AND started_at BETWEEN ? AND ? "
                                  "AND (? IS NULL OR cwd=?) ORDER BY started_at",
                                  (*_COMMAND_LINE, start, start + _OPENS_WITHIN, folder, folder)):
                tip = self._resolve(row["id"], {})  # empty when the store is busy
                if tip and tip["id"] not in taken and tip.get("ended_at") is None:
                    found[i] = tip["id"]
                    taken.add(tip["id"])
                    break
        return found

    def _first_prompt(self, sid, length):
        rows = self.query("SELECT substr(content, 1, ?) AS content FROM messages WHERE session_id=? "
                          "AND role='user' AND length(trim(content, ' ' || char(9,10,13))) > 0 "
                          "ORDER BY id LIMIT 1", (length, sid))
        return rows[0]["content"] if rows else None

    def first_user(self, sid):
        return title_snippet(self._first_prompt(sid, 500), 300)

    def _title(self, chain, label, *, root_first=False):
        for row in reversed(chain) if root_first else chain:
            if title := _text(row.get("title")):
                return title
        root = chain[-1] if chain else {}
        if root.get("source") == "oneshot":
            if title := one_shot_title(self._first_prompt(root["id"], 8000), root.get("cwd")):
                return title
        for row in reversed(chain):
            if text := self.first_user(row["id"]):
                return title_snippet(text)
        return f"{label} chat" if label and label != "CLI" else label or "Chat"

    def model_route(self, row, metadata, started_at, *, use_default=True):
        """Prefer the live override and real replies, not auxiliary title/compression model calls.

        The bot's configured model stands in for a session that has made no call yet, or a cron run that names no
        model. `use_default=False` is for a chat that was not found: it may be on any model, so it gets none."""
        try:
            config = _mapping(json.loads(row.get("model_config") or "{}"))
        except (TypeError, ValueError):
            config = {}
        runtime = _mapping(config.get("gateway_runtime"))
        usage = {}
        if row and isinstance(started_at, (int, float)):
            usage = next(iter(self.query(
                "SELECT model, billing_provider FROM session_model_usage WHERE session_id=? "
                "AND coalesce(task, '')='' AND last_seen>=? ORDER BY last_seen DESC LIMIT 1",
                (row["id"], started_at))), {})
        routes = [(_text(d.get("model")), _text(d.get("provider")) or _text(d.get("billing_provider")))
                  for d in (metadata, usage, runtime, row)]
        if use_default:
            default_model, default_provider = self.defaults
            routes.append((_text(default_model), _text(default_provider)))
        model = next((m for m, _ in routes if m), None)
        provider = next((p for m, p in routes if p and (m == model or m is None)), None)
        return {"model": model, "provider": provider}

    def chat(self, sid, *, metadata=None, surface=None, started_at=None):
        metadata = _mapping(metadata)
        row = self._resolve(sid, metadata)
        chain = self._ancestry(row)
        label = source_label(metadata.get("platform")) or source_label(surface) or source_label(row.get("source"))
        return {
            "session_id": row.get("id"), "title": self._title(chain, label),
            "source": row.get("source") or metadata.get("platform"), "source_label": label,
            **self.model_route(row, metadata, started_at, use_default=bool(row)),
        }

    def chats(self, leases):
        """(lease, chat) for each running chat in the gateway's lease registry, one row per session."""
        opened = self._command_line_sessions(leases)
        rows = [(lease, self.chat(opened.get(i) or lease.get("session_id"), metadata=lease.get("metadata"),
                                  surface=lease.get("surface"), started_at=lease.get("started_at")))
                for i, lease in enumerate(leases)]
        # While it answers a command-line run the gateway holds a lease on it too, as a "Desktop" chat.
        own = {chat["session_id"] for lease, chat in rows if lease.get("surface") == "cli"} - {None}
        return [(lease, chat) for lease, chat in rows
                if lease.get("surface") == "cli" or chat["session_id"] not in own]

    def parent_title(self, subagent):
        chain = self._ancestry(subagent, skip_workers=True)
        if chain:
            return self._title(chain, source_label(chain[-1].get("source")), root_first=True)
        return None


def with_phone_turns(payload, turns, profile_home):
    """The bridge may be tracking a phone reply before/without a gateway registry lease."""
    agents = payload.setdefault("agents", [])
    bots = {b.get("id"): b for b in payload.get("bots", [])}
    for turn in turns:
        if turn["done"]:
            continue
        profile, sid = turn["profile"], turn["session_id"]
        bot = bots.get(profile, {})
        start = turn.get("started_at")
        sessions = AgentSessions(profile_home(profile), bot.get("model"), bot.get("provider"))
        info = sessions.chat(sid, surface="phone", started_at=start)
        chat_id = info["session_id"] or sid
        same = next((a for a in agents if a.get("kind") in ("chat", "phone") and a.get("profile") == profile
                     and a.get("session_id") in (sid, chat_id)), None)
        if same is not None:
            same.update(kind="phone", source_label="Phone")
        else:
            agents.append({**info, "kind": "phone", "profile": profile, "session_id": chat_id,
                           "started_at": datetime.fromtimestamp(start, timezone.utc).isoformat() if start else None,
                           "age_s": turn["age"]})
            if bot:
                bot["running"] = (bot.get("running") or 0) + 1
    return payload
