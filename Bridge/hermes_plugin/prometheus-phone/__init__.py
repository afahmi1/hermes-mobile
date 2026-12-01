"""Prometheus phone context: tell the agent when a message came from the Prometheus iPhone app.

The Hermes Mobile bridge writes a marker file for every turn it submits
(``<hermes root>/mobile/phone-turns/<session id>.<turn key>.json``) and deletes it when the turn ends. For a
session with a fresh marker, this plugin's ``pre_llm_call`` hook returns ``PHONE_NOTE``. Hermes adds hook context
to that turn's user message (never the system prompt), so prompt caching is unaffected and a desktop turn in the
same chat gets nothing.

The hook runs at the start of every turn in every chat, so it is cheap (one small directory listing) and never
raises. It reads state.db only while some phone turn is live and the session has no marker of its own: Hermes may
have compressed the chat into a continuation after the bridge resumed it, and the marker names the parent.
"""
from __future__ import annotations

import json
import os
import sqlite3
import time
from pathlib import Path

# The whole note the agent sees. Every claim here must stay true of the app (docs/message-format.md).
PHONE_NOTE = """[Prometheus phone] The user sent this message from the Prometheus app on their iPhone and will read your reply there, on a small screen, likely away from the computer.
- Lead with the answer. Keep it short and scannable: brief paragraphs, lists, small tables.
- When you write, change or point to a file the user will want to read, show it inline: its content in a fenced code block with a language, or the key excerpt if it is long. A bare path is not enough.
- Put each command or block of text to paste in its own fenced code block; each gets a Copy button. Short tokens (ids, flags, names) go in `inline code`, which copies on tap.
- Full paths like /Users/... or ~/... (no spaces) are tappable and open the file in Quick Look. Keep them short.
- For generated media you intend to send, save a copy under the active Hermes home in cache/generated/<unique-folder>/ and put MEDIA:/absolute/path/to/copy on its own line. Keep any requested project copy too.
- Renders: Markdown headings, lists, quotes, > [!NOTE] callouts, tables, code blocks, links. Does not render: HTML, ::preview widgets or other desktop-only UI.
This note covers this message only; don't mention it."""

MARKER_DIR = ("mobile", "phone-turns")
MAX_LIFETIME = 6 * 3600  # a marker claiming to live longer than this is not one the bridge wrote
MAX_MARKER_BYTES = 4096
LINEAGE_HOPS = 4


def _root_of(home: Path) -> Path:
    return home.parent.parent if home.parent.name == "profiles" else home


def _hermes_home() -> Path | None:
    try:
        from hermes_constants import get_hermes_home
        return Path(get_hermes_home())
    except Exception:
        env = os.environ.get("HERMES_HOME")
        return Path(env) if env else None


def _marker_dirs() -> list[Path]:
    """Where the bridge keeps markers: the Hermes root (a profile's turns too), plus this home in case it differs."""
    out: list[Path] = []
    home = _hermes_home()
    candidates = []
    override = os.environ.get("HM_PHONE_TURNS_DIR")
    if override:
        out.append(Path(override))
    if home is not None:
        candidates += [_root_of(home), home]
    try:
        from hermes_constants import get_default_hermes_root
        candidates.append(Path(get_default_hermes_root()))
    except Exception:
        pass
    for base in candidates:
        d = base.joinpath(*MARKER_DIR)
        if d not in out:
            out.append(d)
    return out


def _fresh(path: Path, sid: str, now: float) -> bool:
    try:
        if path.stat().st_size > MAX_MARKER_BYTES:
            return False
        data = json.loads(path.read_text(encoding="utf-8"))
        created, expires = float(data["created"]), float(data["expires"])
        if data.get("session_id") != sid:
            return False
    except Exception:
        return False
    return created - 60 <= now < expires and expires - created <= MAX_LIFETIME


def live_sessions(now: float | None = None) -> set[str]:
    """Session ids with a fresh phone-turn marker."""
    now = time.time() if now is None else now
    out: set[str] = set()
    for d in _marker_dirs():
        try:
            entries = list(os.scandir(d))
        except OSError:
            continue
        for entry in entries:
            name = entry.name
            if not name.endswith(".json"):
                continue
            sid, dot, _key = name[:-5].rpartition(".")
            if dot and sid and sid not in out and _fresh(Path(entry.path), sid, now):
                out.add(sid)
    return out


def _compressed_from(sid: str) -> list[str]:
    """The chats this session continues after compression, nearest first. A subagent's session is never a
    continuation of the chat that started it, so it stops the walk."""
    home = _hermes_home()
    if home is None:
        return []
    db_path = home / "state.db"
    if not db_path.is_file():
        return []
    out: list[str] = []
    try:
        uri = db_path.resolve().as_uri() + "?mode=ro"
        db = sqlite3.connect(uri, uri=True, timeout=0.2)
        try:
            current = sid
            for _ in range(LINEAGE_HOPS):
                row = db.execute("SELECT parent_session_id, source FROM sessions WHERE id = ?", (current,)).fetchone()
                if not row or not row[0] or row[1] == "subagent":
                    break
                parent = db.execute("SELECT end_reason FROM sessions WHERE id = ?", (row[0],)).fetchone()
                if not parent or "compression" not in str(parent[0] or ""):
                    break
                out.append(row[0])
                current = row[0]
        finally:
            db.close()
    except Exception:
        return out
    return out


def phone_context(session_id=None, **_kwargs):
    """pre_llm_call: the phone note for a turn the bridge submitted, otherwise nothing."""
    try:
        sid = str(session_id or "")
        if not sid:
            return None
        live = live_sessions()
        if not live:
            return None
        if sid in live or any(parent in live for parent in _compressed_from(sid)):
            return {"context": PHONE_NOTE}
    except Exception:
        pass
    return None


def register(ctx):
    ctx.register_hook("pre_llm_call", phone_context)
