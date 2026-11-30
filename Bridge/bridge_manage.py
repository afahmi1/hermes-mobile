"""Managed overlay for owner management: managed projects, archive tombstones, app personas and persona chats.

Own SQLite file (STATE_DIR/manage/manage.db). The operator's catalog file and Hermes's profiles/ are never
written: archiving is a logical tombstone here, and deleting nothing means restore brings everything back.
"""
import hashlib
import json
import os
import re
import secrets
import sqlite3
import threading
import time
import unicodedata
from contextlib import closing

MAX_MANAGED_PROJECTS = 64
MAX_PERSONAS = 64
TITLE_MAX, SUMMARY_MAX, NAME_MAX, PERSONA_MAX = 120, 1000, 60, 4096
PROJECT_ID_RE = re.compile(r"[a-z0-9][a-z0-9_-]{0,63}")
PERSONA_ID_RE = re.compile(r"persona-[0-9a-f]{8}")

_SCHEMA = """
CREATE TABLE IF NOT EXISTS projects(id TEXT PRIMARY KEY, title TEXT NOT NULL, summary TEXT, created REAL NOT NULL);
CREATE TABLE IF NOT EXISTS archived_projects(id TEXT PRIMARY KEY, ts REAL NOT NULL);
CREATE TABLE IF NOT EXISTS personas(id TEXT PRIMARY KEY, name TEXT NOT NULL, persona TEXT NOT NULL,
    host TEXT NOT NULL, created REAL NOT NULL, archived INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS archived_bots(id TEXT PRIMARY KEY, ts REAL NOT NULL);
CREATE TABLE IF NOT EXISTS persona_chats(host TEXT NOT NULL, sid TEXT NOT NULL, persona TEXT NOT NULL,
    title TEXT NOT NULL, created REAL NOT NULL, PRIMARY KEY(host, sid));
CREATE TABLE IF NOT EXISTS project_meta(id TEXT PRIMARY KEY, origin TEXT NOT NULL, state TEXT NOT NULL,
    terms TEXT NOT NULL DEFAULT '[]', chats TEXT NOT NULL DEFAULT '[]', written TEXT NOT NULL DEFAULT '{}',
    days INTEGER NOT NULL DEFAULT 0, created REAL NOT NULL, updated REAL NOT NULL);
CREATE TABLE IF NOT EXISTS dismissed_topics(fp TEXT PRIMARY KEY, terms TEXT NOT NULL, chats TEXT NOT NULL, ts REAL NOT NULL);
CREATE TABLE IF NOT EXISTS detector_state(key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS project_growth(id TEXT PRIMARY KEY, refreshed REAL NOT NULL DEFAULT 0,
    changes TEXT NOT NULL DEFAULT '{}', unlinked TEXT NOT NULL DEFAULT '[]', pending TEXT NOT NULL DEFAULT '[]');
"""
# Projects that grow (Build 59), Hermes-made or not: when Hermes last changed one on its own (`refreshed`, and what
# changed), chats he took out of it (never linked again), and chats linked by the quick check that still wait for
# the next pass to refresh the project from them.
# Projects Hermes made itself (bridge_autoprojects): origin "chat" (asked for) or "spotted" (noticed). A spotted one
# stays "spotted" until kept or dismissed; dismissing archives it and remembers its topic so it never comes back.
AUTO_ORIGINS = ("chat", "spotted")
AUTO_STATES = ("spotted", "kept", "dismissed")


class ManageError(Exception):
    def __init__(self, message, status=400, code="bad_request"):
        super().__init__(message)
        self.status, self.code = status, code


def _text(value, limit, what, required=True, multiline=False):
    if value is None and not required:
        return None
    if not isinstance(value, str):
        raise ManageError("Bad %s." % what, 400, "bad_request")
    value = value.strip()
    if (required and not value) or len(value.encode("utf-8", "surrogatepass")) > limit:
        raise ManageError("Bad %s." % what, 400, "bad_request")
    try:
        value.encode("utf-8")
    except UnicodeEncodeError:
        raise ManageError("Bad %s." % what, 400, "bad_request") from None
    if any((unicodedata.category(c).startswith("C") and not (multiline and c in "\n\t")) for c in value):
        raise ManageError("Bad %s." % what, 400, "bad_request")
    return value


def slug(title):
    base = re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")[:56].strip("-")
    return base if PROJECT_ID_RE.fullmatch(base or "x") and base else "project"


def _loads(raw, default):
    """JSON of the default's kind, else the default. A number is a number (a float time stored where the default
    is 0 used to read back as 0, so the detector never knew it had just run); no default takes any value."""
    try:
        value = json.loads(raw)
    except (TypeError, ValueError):
        return default
    if default is None:
        return value
    if isinstance(default, (int, float)) and not isinstance(default, bool):
        return value if isinstance(value, (int, float)) and not isinstance(value, bool) else default
    return value if isinstance(value, type(default)) else default


def topic_fp(terms):
    """A stable name for a topic: its sorted terms, hashed."""
    return hashlib.sha256("\x1f".join(sorted(set(terms))).encode("utf-8")).hexdigest()[:32]


class Manage:
    def __init__(self, state_dir):
        self.dir = os.path.join(str(state_dir), "manage")
        os.makedirs(self.dir, 0o700, exist_ok=True)
        os.chmod(self.dir, 0o700)
        self.path = os.path.join(self.dir, "manage.db")
        self.lock = threading.Lock()
        # O_NOFOLLOW is POSIX-only; Windows relies on the per-user %LOCALAPPDATA% ACL (see bridge_owner).
        fd = os.open(self.path, os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0), 0o600)
        os.close(fd)
        os.chmod(self.path, 0o600)
        with self._db() as db:
            db.executescript(_SCHEMA)

    def _db(self):
        c = sqlite3.connect(self.path, timeout=10, isolation_level=None)
        c.row_factory = sqlite3.Row
        return _Conn(c)

    # ---- projects ----
    @staticmethod
    def _project(r, meta=None):
        out = {"id": r["id"], "title": r["title"], "summary": r["summary"], "bot_ids": [], "sources": [],
               "related_files": [], "managed": True}
        if meta is not None and meta["state"] != "dismissed":
            out["auto"] = {"origin": meta["origin"], "state": meta["state"], "chats": len(_loads(meta["chats"], [])),
                           "days": meta["days"], "created": meta["created"]}
        return out

    def managed_projects(self):
        with self._db() as db:
            meta = {m["id"]: m for m in db.execute("SELECT * FROM project_meta")}
            return [self._project(r, meta.get(r["id"])) for r in db.execute("SELECT * FROM projects ORDER BY created, id")]

    def archived_projects(self):
        with self._db() as db:
            return {r["id"] for r in db.execute("SELECT id FROM archived_projects")}

    def managed_ids(self):
        return {p["id"] for p in self.managed_projects()}

    def create_project(self, title, summary, pid, catalog_ids):
        title = _text(title, TITLE_MAX, "title")
        summary = _text(summary, SUMMARY_MAX, "summary", required=False) or None
        if pid is not None and (not isinstance(pid, str) or not PROJECT_ID_RE.fullmatch(pid)):
            raise ManageError("Bad id.", 400, "bad_request")
        with self.lock, self._db() as db:
            db.execute("BEGIN IMMEDIATE")
            taken = set(catalog_ids) | {r["id"] for r in db.execute("SELECT id FROM projects")} \
                | {r["id"] for r in db.execute("SELECT id FROM archived_projects")}
            if db.execute("SELECT COUNT(*) FROM projects").fetchone()[0] >= MAX_MANAGED_PROJECTS:
                raise ManageError("Too many managed projects.", 409, "limit")
            if pid is None:
                base = slug(title)
                pid, n = base, 1
                while pid in taken:
                    n += 1
                    pid = "%s-%d" % (base[:60], n)
                if not PROJECT_ID_RE.fullmatch(pid):
                    raise ManageError("Bad id.", 400, "bad_request")
            elif pid in taken:
                raise ManageError("That project id is taken.", 409, "id_taken")
            db.execute("INSERT INTO projects VALUES(?,?,?,?)", (pid, title, summary, time.time()))
            return {"id": pid, "title": title, "summary": summary, "bot_ids": [], "sources": [],
                    "related_files": [], "managed": True}

    def update_project(self, pid, body):
        with self.lock, self._db() as db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute("SELECT * FROM projects WHERE id=?", (pid,)).fetchone()
            if row is None:
                raise ManageError("Not found.", 404, "not_found")
            title, summary = row["title"], row["summary"]
            if "title" in body:
                title = _text(body["title"], TITLE_MAX, "title")
            if "summary" in body:
                summary = _text(body["summary"], SUMMARY_MAX, "summary", required=False) or None
            db.execute("UPDATE projects SET title=?, summary=? WHERE id=?", (title, summary, pid))
            return {"id": pid, "title": title, "summary": summary, "bot_ids": [], "sources": [],
                    "related_files": [], "managed": True}

    def archive_project(self, pid):
        with self.lock, self._db() as db:
            db.execute("INSERT OR IGNORE INTO archived_projects VALUES(?,?)", (pid, time.time()))

    def restore_project(self, pid):
        with self.lock, self._db() as db:
            db.execute("BEGIN IMMEDIATE")
            restored = db.execute("DELETE FROM archived_projects WHERE id=?", (pid,)).rowcount > 0
            meta = db.execute("SELECT * FROM project_meta WHERE id=?", (pid,)).fetchone()
            if restored and meta is not None and meta["state"] == "dismissed":
                # Bringing a dismissed suggestion back is keeping it: its topic may be suggested again later.
                db.execute("DELETE FROM dismissed_topics WHERE fp=?", (topic_fp(_loads(meta["terms"], [])),))
                db.execute("UPDATE project_meta SET state='kept', updated=? WHERE id=?", (time.time(), pid))
            return restored

    # ---- projects Hermes made (bridge_autoprojects) ----
    @staticmethod
    def _meta(r):
        return {"id": r["id"], "origin": r["origin"], "state": r["state"], "terms": _loads(r["terms"], []),
                "chats": [tuple(c) for c in _loads(r["chats"], []) if isinstance(c, list) and len(c) == 2],
                "written": _loads(r["written"], {}), "days": r["days"], "created": r["created"], "updated": r["updated"]}

    def meta(self, pid):
        with self._db() as db:
            r = db.execute("SELECT * FROM project_meta WHERE id=?", (pid,)).fetchone()
            return self._meta(r) if r else None

    def all_meta(self):
        with self._db() as db:
            return [self._meta(r) for r in db.execute("SELECT * FROM project_meta ORDER BY created, id")]

    def save_meta(self, pid, origin, state, terms, chats, written, days):
        if origin not in AUTO_ORIGINS or state not in AUTO_STATES:
            raise ManageError("Bad project origin.", 400, "bad_request")
        now = time.time()
        row = (json.dumps(sorted(set(terms))), json.dumps(sorted({tuple(c) for c in chats})), json.dumps(written, sort_keys=True))
        with self.lock, self._db() as db:
            db.execute("INSERT INTO project_meta(id,origin,state,terms,chats,written,days,created,updated) "
                       "VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET terms=excluded.terms, "
                       "chats=excluded.chats, written=excluded.written, days=excluded.days, updated=excluded.updated",
                       (pid, origin, state, *row, int(days), now, now))

    def keep_project(self, pid):
        """A spotted project becomes an ordinary one (its badge goes). False when it isn't a spotted project."""
        with self.lock, self._db() as db:
            return db.execute("UPDATE project_meta SET state='kept', updated=? WHERE id=? AND state='spotted'",
                              (time.time(), pid)).rowcount > 0

    def dismiss_project(self, pid):
        """Archive a spotted project and remember its topic (terms and chats) so it is never suggested again."""
        with self.lock, self._db() as db:
            db.execute("BEGIN IMMEDIATE")
            r = db.execute("SELECT * FROM project_meta WHERE id=? AND state='spotted'", (pid,)).fetchone()
            if r is None:
                return False
            now = time.time()
            terms = _loads(r["terms"], [])
            db.execute("INSERT OR REPLACE INTO dismissed_topics VALUES(?,?,?,?)", (topic_fp(terms), r["terms"], r["chats"], now))
            db.execute("INSERT OR IGNORE INTO archived_projects VALUES(?,?)", (pid, now))
            db.execute("UPDATE project_meta SET state='dismissed', updated=? WHERE id=?", (now, pid))
            return True

    def dismissed_topics(self):
        with self._db() as db:
            return [{"terms": set(_loads(r["terms"], [])),
                     "chats": {tuple(c) for c in _loads(r["chats"], []) if isinstance(c, list) and len(c) == 2}}
                    for r in db.execute("SELECT * FROM dismissed_topics")]

    def detector_get(self, key, default=None):
        with self._db() as db:
            r = db.execute("SELECT value FROM detector_state WHERE key=?", (key,)).fetchone()
            return _loads(r["value"], default) if r else default

    def detector_set(self, key, value):
        with self.lock, self._db() as db:
            db.execute("INSERT OR REPLACE INTO detector_state VALUES(?,?)", (key, json.dumps(value, sort_keys=True)))

    # ---- projects that grow (bridge_autoprojects, Build 59) ----
    @staticmethod
    def _keys(raw):
        return {tuple(c) for c in _loads(raw, []) if isinstance(c, list) and len(c) == 2}

    def _growth(self, r):
        return {"id": r["id"], "refreshed": r["refreshed"], "changes": _loads(r["changes"], {}),
                "unlinked": self._keys(r["unlinked"]), "pending": self._keys(r["pending"])}

    def growth(self, pid):
        with self._db() as db:
            r = db.execute("SELECT * FROM project_growth WHERE id=?", (pid,)).fetchone()
            return self._growth(r) if r else {"id": pid, "refreshed": 0, "changes": {}, "unlinked": set(), "pending": set()}

    def all_growth(self):
        with self._db() as db:
            return {r["id"]: self._growth(r) for r in db.execute("SELECT * FROM project_growth")}

    def _growth_row(self, db, pid):
        db.execute("INSERT OR IGNORE INTO project_growth(id) VALUES(?)", (pid,))
        return self._growth(db.execute("SELECT * FROM project_growth WHERE id=?", (pid,)).fetchone())

    def mark_grown(self, pid, changes, now=None):
        """Hermes just changed this project on its own: the phone shows "Updated by Hermes" until he opens it."""
        now = time.time() if now is None else now
        with self.lock, self._db() as db:
            db.execute("BEGIN IMMEDIATE")
            self._growth_row(db, pid)
            db.execute("UPDATE project_growth SET refreshed=?, changes=? WHERE id=?",
                       (now, json.dumps(dict(changes, at=now), sort_keys=True), pid))

    def add_pending(self, pid, keys):
        with self.lock, self._db() as db:
            db.execute("BEGIN IMMEDIATE")
            g = self._growth_row(db, pid)
            db.execute("UPDATE project_growth SET pending=? WHERE id=?",
                       (json.dumps(sorted(g["pending"] | {tuple(k) for k in keys})), pid))

    def clear_pending(self, pid):
        with self.lock, self._db() as db:
            db.execute("UPDATE project_growth SET pending='[]' WHERE id=?", (pid,))

    def add_unlinked(self, pid, key):
        """He took this chat out of the project: never link it to this project again."""
        with self.lock, self._db() as db:
            db.execute("BEGIN IMMEDIATE")
            g = self._growth_row(db, pid)
            db.execute("UPDATE project_growth SET unlinked=?, pending=? WHERE id=?",
                       (json.dumps(sorted(g["unlinked"] | {tuple(key)})), json.dumps(sorted(g["pending"] - {tuple(key)})),
                        pid))
            r = db.execute("SELECT chats FROM project_meta WHERE id=?", (pid,)).fetchone()
            if r is not None:
                left = sorted(self._keys(r["chats"]) - {tuple(key)})
                db.execute("UPDATE project_meta SET chats=?, updated=? WHERE id=?", (json.dumps(left), time.time(), pid))

    def growth_marks(self):
        """{project id: {"at", "chats", "fields", "files"}} for every project Hermes changed on its own."""
        out = {}
        for pid, g in self.all_growth().items():
            if g["refreshed"] > 0:
                c = g["changes"]
                out[pid] = {"at": g["refreshed"], "chats": int(c.get("chats") or 0), "files": int(c.get("files") or 0),
                            "fields": [f for f in c.get("fields") or [] if isinstance(f, str)][:6]}
        return out

    # ---- live bots (tombstones only) ----
    def archived_bots(self):
        with self._db() as db:
            return {r["id"] for r in db.execute("SELECT id FROM archived_bots")}

    def archive_bot(self, pid):
        with self.lock, self._db() as db:
            db.execute("INSERT OR IGNORE INTO archived_bots VALUES(?,?)", (pid, time.time()))

    def restore_bot(self, pid):
        with self.lock, self._db() as db:
            return db.execute("DELETE FROM archived_bots WHERE id=?", (pid,)).rowcount > 0

    # ---- personas ----
    @staticmethod
    def _persona(r):
        return {"id": r["id"], "name": r["name"], "persona": r["persona"], "host": r["host"],
                "managed": True, "archived": bool(r["archived"])}

    def personas(self, archived=False):
        with self._db() as db:
            return [self._persona(r) for r in db.execute(
                "SELECT * FROM personas WHERE archived=? ORDER BY created, id", (1 if archived else 0,))]

    def persona(self, pid):
        with self._db() as db:
            r = db.execute("SELECT * FROM personas WHERE id=?", (pid,)).fetchone()
            return self._persona(r) if r else None

    def create_persona(self, name, persona, host):
        name = _text(name, NAME_MAX, "name")
        persona = _text(persona, PERSONA_MAX, "persona", multiline=True)
        with self.lock, self._db() as db:
            db.execute("BEGIN IMMEDIATE")
            if db.execute("SELECT COUNT(*) FROM personas").fetchone()[0] >= MAX_PERSONAS:
                raise ManageError("Too many bots.", 409, "limit")
            pid = "persona-" + secrets.token_hex(4)
            db.execute("INSERT INTO personas VALUES(?,?,?,?,?,0)", (pid, name, persona, host, time.time()))
            return {"id": pid, "name": name, "persona": persona, "host": host, "managed": True, "archived": False}

    def set_persona_archived(self, pid, archived):
        with self.lock, self._db() as db:
            return db.execute("UPDATE personas SET archived=? WHERE id=? AND archived=?",
                              (1 if archived else 0, pid, 0 if archived else 1)).rowcount > 0

    def link_chat(self, host, sid, persona, title):
        with self.lock, self._db() as db:
            db.execute("INSERT OR REPLACE INTO persona_chats VALUES(?,?,?,?,?)", (host, sid, persona, title, time.time()))

    def persona_for(self, host, sid):
        """The ACTIVE persona linked to (host, sid), else None. Archived personas stop applying."""
        with self._db() as db:
            r = db.execute("SELECT p.* FROM persona_chats c JOIN personas p ON p.id=c.persona "
                           "WHERE c.host=? AND c.sid=? AND p.archived=0", (host, sid)).fetchone()
            return self._persona(r) if r else None


class _Conn:
    def __init__(self, c):
        self.c = c

    def __enter__(self):
        return self.c

    def __exit__(self, et, ev, tb):
        try:
            if self.c.in_transaction:
                self.c.execute("ROLLBACK" if et else "COMMIT")
        finally:
            self.c.close()
        return False
