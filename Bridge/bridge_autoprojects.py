"""Projects that make themselves from chats, and keep growing (Builds 54 and 59).

Three triggers, one result:

- Asked: "make this a project" in a chat. The phone's chat menu and the Projects tab call
  POST /m/autoprojects/from-chat; Hermes itself runs the `hm-project` CLI (Bridge/hm_project.py) when asked in words.
- Noticed: a background pass (shortly after the bridge starts, then every RUN_EVERY) finds a topic he came back to
  in >= MIN_CHATS chats on >= MIN_DAYS days within WINDOW_DAYS that no project holds yet, and makes a "Spotted by
  Hermes" project he can keep or dismiss. The first pass after an upgrade looks back over the whole window and may
  make up to MAX_CREATED_FIRST at once, with files and rules filled in.
- Coming back: the same pass links new chats about an existing project to it and refreshes the project's
  Context.md, rules, instructions and files from them. A cheap word-and-folder check also runs when a reply
  finishes (quick_link), so a chat that plainly belongs lands in its project right away; the next pass's one LLM
  call refreshes the project from it.

Every draft is ONE auxiliary LLM call on the bot's own Hermes config (agent.auxiliary_client.call_llm, task
"project_drafting", in a child process like bridge_titles). It drafts title, summary, rules (hard do's and don'ts),
instructions (goals, how to work, where things live) and context; the bridge adds Context.md's key paths and chats
itself. Files come from what the chats wrote or edited (their tool calls), what they named, the key docs of the
repos they worked in (README, AGENTS.md, DESIGN.md) and matching notes in the Obsidian vault, and only when they
sit inside an allowed root, are not credentials or secrets, are small, and are not a private or money bot's.

What Hermes writes it remembers by hash (project_meta.written). Something he edited by hand is never replaced: a
refresh adds a dated "Hermes suggests" section to Context.md instead. Projects he made himself only ever get chats
linked (and those chats' files kept as artifacts); their instructions, rules and files stay his.

Stdlib only. The bridge hands in everything that touches its state (an Env object), so tests run on fakes.
Nothing from a transcript is ever logged.
"""
import base64
import hashlib
import hmac
import json
import math
import os
import re
import secrets
import subprocess
import sys
import threading
import time
from collections import Counter
from pathlib import Path

import bridge_manage
import bridge_transcript as transcript
import bridge_workspaces
from bridge_workspaces import WorkspaceError

SETTING = "HERMES_MOBILE_AUTOPROJECTS"   # "0" turns the background pass off; asking still works
VERSION = 59                             # a pass from an older build (or none yet) makes the next one a look back
WINDOW_DAYS = 30
HISTORY_DAYS = 180                       # the longer look back that tells a recurring topic from a common word
MAX_HISTORY = 1000                       # chats per bot in that look back
MIN_CHATS = 3
MIN_DAYS = 2                             # Build 59 (was 3): two days of coming back already makes it a project
MAX_CHATS_SCANNED = 400                  # per bot, newest first
MAX_LLM_CALLS = 4                        # drafting calls for new topics per pass
MAX_CREATED = 2                          # new projects per pass
MAX_CREATED_FIRST = 3                    # the first pass after an upgrade looks back over the whole window
MAX_REFRESH = 3                          # existing projects refreshed (one LLM call each) per pass
RUN_EVERY = 5 * 3600                     # the pass runs at most this often, restarts included
START_DELAY = 120                        # after the bridge starts, before the first pass
QUICK_DELAY = 90                         # after a reply finishes, before the quick link check reads the chat
REJECT_TTL = 14 * 86400                  # a topic the model turned down is re-asked only after this, and grown
MAX_RELATED = 5                          # other chats offered to the model when one chat is made a project
MAX_NEW_PER_REFRESH = 6                  # new chats offered to one refresh call
MAX_FILE_CANDIDATES = 30
MAX_FILES = 10                           # files kept per draft (context files plus artifacts)
MAX_FILE_BYTES = 8 * 1024 * 1024
MAX_FILES_BYTES = 24 * 1024 * 1024
MAX_VAULT_NOTES = 2
MAX_VAULT_SCAN = 600
PROMPT_BUDGET = 16000                    # characters of transcript excerpts in one prompt
TITLE_MAX, SUMMARY_MAX = 60, 300
INSTRUCTIONS_MAX = 2400                  # the store allows 4096 bytes
RULES_MAX = 1600                         # the store allows 4096 bytes
CONTEXT_MAX = 6000                       # a context file holds 8192 bytes
CONTEXT_NAME = "Context.md"
CONTEXT_FILE_BYTES = 8192
CONTEXT_EXTS = {".md", ".txt", ".csv", ".json"}
REPO_DOCS = ("AGENTS.md", "DESIGN.md", "README.md")
SKIP_SOURCES = ("subagent", "tool", "cron", "oneshot")
# Money and private bots never feed a project, whatever an operator list says: their chats stay in their own
# profile, and their folders (and any folder named like one) are never a project's files.
MONEY_PARTS = frozenset({"trading", "robinhood", "portfolio", "stocks", "trader", "finance", "bank", "banking",
                         "captain", "captains", "journal", "health", "bacta", "medical", "doctor", "wellness"})
PRIVATE_DIRS = frozenset({"daily", "journal", "journals", "health", "private", "secrets", "inbox"})
# Words that make a vault note about money (a trading lab, a portfolio review): such a note never joins another
# project as a topic match, whatever folder it sits in.
MONEY_TEXT = frozenset({"trading", "trade", "trades", "trader", "robinhood", "portfolio", "brokerage", "stocks",
                        "ticker", "tickers", "equities", "options", "dividend", "dividends"})
MONEY_TEXT_HITS = 4

LOCAL_HEADER = "X-Hermes-Local"
LOCAL_SKEW = 120


class AutoError(Exception):
    def __init__(self, message, status=400, code="bad_request"):
        super().__init__(message)
        self.status, self.code = status, code


def is_money_bot(pid):
    return bool(set(re.split(r"[-_]", str(pid))) & MONEY_PARTS)


def _name_parts(name):
    """'CaptainsLog' -> {captains, log}; 'bacta-protocol' -> {bacta, protocol}."""
    out = set()
    for piece in re.split(r"[-_. ]+", str(name)):
        out |= {w.lower() for w in re.findall(r"[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+", piece)}
    return out


def private_path(path, leaf=False):
    """True for a path in a money or private bot's folder, or under a folder named like one (journal, health,
    trading, ...). `leaf` checks the file's own name too (vault notes are named for their topic)."""
    parts = Path(path).parts
    names = parts if leaf else parts[:-1]
    return any(_name_parts(n) & MONEY_PARTS for n in names)


def _env(env, name, default):
    """An optional Env hook: tests' fakes may not have it."""
    fn = getattr(env, name, None)
    if fn is None:
        return default
    try:
        return fn()
    except Exception:  # noqa: BLE001  (a hook that fails behaves like one that isn't there)
        return default


# ---------- local CLI signature ----------
def local_key(secret):
    """The key the CLI signs with: derived from the bridge secret, so only a process that can read it can sign."""
    return hmac.new(bytes(secret), b"hermes-mobile local cli v1", hashlib.sha256).digest()


def local_signature(key, method, path, ts, nonce, body=b""):
    msg = "\n".join(["v1", method.upper(), path, str(int(ts)), nonce, hashlib.sha256(body or b"").hexdigest()])
    return hmac.new(key, msg.encode(), hashlib.sha256).hexdigest()


def local_header(secret, method, path, body=b"", now=None):
    ts, nonce = int(now if now is not None else time.time()), secrets.token_hex(12)
    return "v1 %d %s %s" % (ts, nonce, local_signature(local_key(secret), method, path, ts, nonce, body))


class Nonces:
    """Replay guard for signed local requests: each nonce works once inside the clock window."""

    def __init__(self):
        self._seen, self._lock = {}, threading.Lock()

    def check(self, secret, header, method, path, body, now=None):
        now = time.time() if now is None else now
        parts = (header or "").split(" ")
        if len(parts) != 4 or parts[0] != "v1" or not parts[1].isdigit() or not re.fullmatch(r"[0-9a-f]{16,64}", parts[2]):
            return False
        ts, nonce, sig = int(parts[1]), parts[2], parts[3]
        if abs(now - ts) > LOCAL_SKEW:
            return False
        want = local_signature(local_key(secret), method, path, ts, nonce, body)
        if not hmac.compare_digest(want.encode(), sig.encode()):
            return False
        with self._lock:
            for n, t in list(self._seen.items()):
                if now - t > 2 * LOCAL_SKEW:
                    del self._seen[n]
            if nonce in self._seen:
                return False
            self._seen[nonce] = now
        return True


# ---------- words ----------
_STOP = frozenset("""
a about above after again against all almost also am an and any are aren as at be because been before being below
between both but by can cannot could did didn do does doesn doing don done down during each either else even ever
every few for from further get gets getting got had has have having he her here hers him his how i if in into is
isn it its itself just let lets like make makes making made me might more most much my need needs no nor not now of
off on once one only or other our out over own please same she should so some still such than that the their them
then there these they this those through to too two under until up upon us very want wants was we were what when
where which while who whom why will with without would yes you your yours ok okay hey hi hello thanks thank sure
really maybe thing things stuff way use uses using used see look looks looking try tries trying tried go going goes
gonna know think right back fix fixes fixed fixing add adds added adding set sets setting setup check checks checked
checking test tests tested testing run runs ran running update updates updated updating help issue issues error
errors problem problems change changes changed work works worked working show shows find finds create creates created
today tomorrow yesterday time day days week chat chats message messages reply replies hermes new old good bad
something anything everything nothing why what into via per etc vs again already instead another next last first
model models context token tokens usage cost costs session sessions prompt prompts app apps bot bots agent agents
file files folder folders path paths image images screenshot screenshots photo photos jpg jpeg png heic pdf http
https www com url urls link links user users mac macos iphone phone repo repos github code tool tools project
projects documents desktop download downloads afahmi local setting settings config option options thing turn
explain explains review reviews remove removes replace replaces kill kills rename renames integrate optimize
configure diagnose resync refresh gather pick list lists play send sends sent sending verify verifies tweak revert
limit merge enable enables disable disables install installs open opens close closes start starts stop stops restart
debug improve clean move copy write writes read reads latest previous missing inconsistent connectivity environment
perform expect expecting response responses unspecified item items around value values does work quick small big
""".split())
_WORD = re.compile(r"[a-z][a-z0-9]+|[0-9]+[a-z][a-z0-9]*")
# What the bridge appends to a message it forwards (workspace context, the output-folder note, an app persona).
_BRIDGE_TAIL = re.compile(r"\s*(?:Workspace context, supplied by the user for this request|Project output: save any file"
                          r"|App persona for this chat, set by the user)")
# Markers, links and paths: they name files, not topics.
_NOISE = re.compile(r"\[(?:Image attached at|Pasted text #\d+|User sent audio)[^\]]*\]|MEDIA:\S+|@\w+:\S+"
                    r"|https?://\S+|(?:~|/)(?:[\w.@+-]+/)+[\w.@+-]*")


def person_message(raw):
    """What he typed in one user turn: harness walls, notices and the bridge's own appended notes removed."""
    text = _text(raw)
    if not text:
        return ""
    verdict, body, _ = transcript.classify_user_text(text)
    if verdict != "user" or transcript._is_wall(body):
        return ""
    m = _BRIDGE_TAIL.search(body)
    return (body[:m.start()] if m else body).strip()


def person_words(raw):
    """person_message without markers, links and paths: the words a topic is made of."""
    return _NOISE.sub(" ", person_message(raw)).replace("`", " ").strip()


def stem(word):
    w = word
    if len(w) > 4 and w.endswith("ies"):
        w = w[:-3] + "y"
    elif len(w) > 3 and w.endswith("s") and not w.endswith(("ss", "us", "is")):
        w = w[:-1]
    if len(w) > 5 and w.endswith("ing"):
        w = w[:-3]
    elif len(w) > 4 and w.endswith("ed"):
        w = w[:-2]
    return w


def terms(text):
    """The distinctive words of a text: lowercase, no stopwords, lightly stemmed."""
    out = set()
    for raw in _WORD.findall((text or "").lower()):
        if len(raw) < 3 and not any(ch.isdigit() for ch in raw):
            continue
        if raw in _STOP:
            continue
        w = stem(raw)
        if w in _STOP or len(w) < 2:
            continue
        out.add(w)
    return out


def jaccard(a, b):
    a, b = set(a), set(b)
    return len(a & b) / len(a | b) if (a or b) else 0.0


# ---------- chats ----------
class Chat:
    """One conversation as the phone shows it: a root session plus its compression continuations."""
    __slots__ = ("profile", "sid", "title", "terms", "title_terms", "days", "last", "ids", "messages", "cwd",
                 "activity", "roots")

    def __init__(self, profile, sid, title, terms_, days, last, ids, messages, cwd=None, title_terms=None):
        self.profile, self.sid, self.title, self.terms = profile, sid, title, set(terms_)
        self.days, self.last, self.ids, self.messages, self.cwd = set(days), last, list(ids), messages, cwd
        self.title_terms = set(title_terms) if title_terms is not None else terms(title)
        self.activity, self.roots = None, Counter()

    @property
    def key(self):
        return (self.profile, self.sid)


def _cols(con, table):
    try:
        return {r[1] for r in con.execute("PRAGMA table_info(%s)" % table)}
    except Exception:
        return set()


def _text(raw):
    if not isinstance(raw, str):
        return ""
    s = raw.strip()
    if s.startswith("[{"):
        try:
            parts = json.loads(s)
        except ValueError:
            return s
        if isinstance(parts, list):
            return " ".join(p["text"] for p in parts if isinstance(p, dict) and isinstance(p.get("text"), str))
    return s


def _day(ts):
    return time.strftime("%Y-%m-%d", time.localtime(float(ts)))


class _Sessions:
    """Read-only lookups on one bot's state.db, tolerant of older and newer schemas."""

    def __init__(self, con):
        self.con = con
        self.cols = _cols(con, "sessions")
        self.mcols = _cols(con, "messages")
        self._rows = {}

    def _select(self):
        def opt(c, default="NULL"):
            return c if c in self.cols else "%s AS %s" % (default, c)
        last = "coalesce(last_activity_at, started_at)" if "last_activity_at" in self.cols else "started_at"
        return ("SELECT id, %s, started_at, %s AS last, %s, %s, %s, %s, %s, %s, %s FROM sessions" % (
            opt("title"), last, opt("parent_session_id"), opt("end_reason"), opt("cwd"), opt("message_count", "0"),
            opt("source", "''"), opt("hidden", "0"), opt("archived", "0")), last)

    def row(self, sid):
        if sid not in self._rows:
            sql, _ = self._select()
            r = self.con.execute(sql + " WHERE id=?", (sid,)).fetchone()
            self._rows[sid] = dict(r) if r is not None else None
        return self._rows[sid]

    def recent(self, since, limit):
        sql, last = self._select()
        where = [last + " >= ?"]
        if "hidden" in self.cols:
            where.append("coalesce(hidden,0)=0")
        if "archived" in self.cols:
            where.append("coalesce(archived,0)=0")
        if "source" in self.cols:
            where.append("coalesce(source,'') NOT IN (%s)" % ",".join("'%s'" % s for s in SKIP_SOURCES))
        rows = [dict(r) for r in self.con.execute(sql + " WHERE " + " AND ".join(where) + " ORDER BY last DESC LIMIT %d"
                                                  % int(limit), (since,))]
        for r in rows:
            self._rows[r["id"]] = r
        return rows

    def root(self, sid):
        """The chat a session belongs to: walk up while the parent ended by compression (a continuation)."""
        cur, seen = sid, set()
        while cur not in seen and len(seen) < 32:
            seen.add(cur)
            row = self.row(cur)
            if row is None or not row.get("parent_session_id"):
                break
            parent = self.row(row["parent_session_id"])
            if parent is None or parent.get("end_reason") != "compression":
                break
            cur = parent["id"]
        return cur

    def lineage(self, root):
        """The root and every compression continuation after it."""
        out, todo = [root], [root]
        while todo and len(out) < 64:
            cur = todo.pop()
            row = self.row(cur)
            if row is None or row.get("end_reason") != "compression":
                continue
            for (child,) in self.con.execute("SELECT id FROM sessions WHERE parent_session_id=?", (cur,)):
                if child not in out:
                    out.append(child)
                    todo.append(child)
        return out

    def user_text(self, ids, newest=False):
        """His first (or latest) words in this chat, skipping harness walls and notices."""
        if not {"session_id", "role", "content"} <= self.mcols or not ids:
            return ""
        order = "timestamp DESC" if "timestamp" in self.mcols and newest else ("timestamp" if "timestamp" in self.mcols else "id")
        q = ",".join("?" for _ in ids)
        for (content,) in self.con.execute("SELECT content FROM messages WHERE session_id IN (%s) AND role='user' "
                                           "ORDER BY %s LIMIT 12" % (q, order), list(ids)):
            text = person_words(content)
            if text:
                return text
        return ""

    def user_days(self, ids, since):
        if not {"session_id", "role", "timestamp"} <= self.mcols or not ids:
            return set()
        q = ",".join("?" for _ in ids)
        return {_day(ts) for (ts,) in self.con.execute(
            "SELECT timestamp FROM messages WHERE session_id IN (%s) AND role='user' AND timestamp >= ?" % q,
            list(ids) + [since]) if ts is not None}

    def chat(self, profile, root, since):
        row = self.row(root)
        if row is None or (row.get("source") or "") in SKIP_SOURCES:
            return None
        ids = self.lineage(root)
        rows = [r for r in (self.row(i) for i in ids) if r is not None]
        title = next((r.get("title") for r in reversed(rows) if r.get("title")), "") or ""
        first, latest = self.user_text(ids), self.user_text(ids, newest=True)
        messages = sum(int(r.get("message_count") or 0) for r in rows)
        days = self.user_days(ids, since)
        words = terms(title) | terms(first[:400]) | terms(latest[:300])
        last = max(float(r.get("last") or r.get("started_at") or 0) for r in rows)
        return Chat(profile, root, title.strip()[:200], words, days, last, ids, messages, row.get("cwd"),
                    title_terms=terms(title))


def list_chats(con, profile, since, limit=MAX_CHATS_SCANNED):
    """Chats active since `since`, newest first, one per conversation (continuations folded into their root)."""
    s = _Sessions(con)
    if not {"id", "started_at"} <= s.cols:
        return []
    out, done = [], set()
    for r in s.recent(since, limit):
        root = s.root(r["id"])
        if root in done:
            continue
        done.add(root)
        c = s.chat(profile, root, since)
        if c is not None and c.messages >= 2 and c.terms and c.days:
            out.append(c)
    return out


def chat_for(con, profile, sid, since):
    """The one chat holding session `sid` (its root), or None when Hermes has no such session."""
    s = _Sessions(con)
    if not {"id", "started_at"} <= s.cols or s.row(sid) is None:
        return None
    chat = s.chat(profile, s.root(sid), since)
    if chat is None:
        raise AutoError("Background and helper chats can't become projects.", 409, "not_a_chat")
    return chat


# ---------- what a chat did on the Mac (its tool calls) ----------
def _args(raw):
    if isinstance(raw, str):
        try:
            raw = json.loads(raw)
        except ValueError:
            return {}
    return raw if isinstance(raw, dict) else {}


def tool_calls(raw):
    """(name, args) for each call in an assistant row's tool_calls JSON, one level into `tool_call` batches."""
    try:
        calls = json.loads(raw) if isinstance(raw, str) else raw
    except ValueError:
        return
    if not isinstance(calls, list):
        return
    for c in calls[:64]:
        if not isinstance(c, dict):
            continue
        fn = c["function"] if isinstance(c.get("function"), dict) else c
        name, args = fn.get("name"), _args(fn.get("arguments"))
        if not isinstance(name, str):
            continue
        if name == "tool_call" and isinstance(args.get("calls"), list):
            for sub in args["calls"][:32]:
                if isinstance(sub, dict) and isinstance(sub.get("name"), str):
                    yield sub["name"], _args(sub.get("arguments"))
            continue
        yield name, args


def _abs(raw):
    if not isinstance(raw, str):
        return None
    p = raw.strip().strip("`\"'")
    if p.startswith("~"):
        p = str(Path.home()) + p[1:]
    if not p.startswith("/") or "\x00" in p or len(p) > 1024:
        return None
    return os.path.normpath(p)


class Activity:
    """Paths only, never contents or command text: files written or edited (path -> newest time), files read,
    and how often each folder was worked in."""
    __slots__ = ("wrote", "read", "dirs")

    def __init__(self):
        self.wrote, self.read, self.dirs = {}, set(), Counter()


def chat_activity(con, ids, limit=800):
    act = Activity()
    cols = _cols(con, "messages")
    if not {"session_id", "role", "tool_calls"} <= cols or not ids:
        return act
    ts = "timestamp" if "timestamp" in cols else "0"
    order = "id DESC" if "id" in cols else ts + " DESC"
    q = ",".join("?" for _ in ids)
    try:
        rows = con.execute("SELECT tool_calls, %s FROM messages WHERE session_id IN (%s) AND role='assistant' "
                           "AND tool_calls IS NOT NULL ORDER BY %s LIMIT %d" % (ts, q, order, int(limit)),
                           list(ids)).fetchall()
    except Exception:  # noqa: BLE001  (an odd schema: no activity, never a failed pass)
        return act
    for raw, when in rows:
        for name, args in tool_calls(raw):
            if name in ("write_file", "patch"):
                p = _abs(args.get("path"))
                if p:
                    act.wrote.setdefault(p, float(when or 0))  # newest first: the first sighting is the latest
                    act.dirs[os.path.dirname(p)] += 2
            elif name == "read_file":
                p = _abs(args.get("path"))
                if p:
                    act.read.add(p)
            elif name in ("terminal", "search_files"):
                d = _abs(args.get("workdir") if name == "terminal" else args.get("path"))
                if d:
                    act.dirs[d] += 1
    return act


class Roots:
    """Where a path's project lives: the nearest folder above it holding .git or .obsidian, below the outermost
    allowed root (never that root itself, so the home is never a project). A git worktree resolves to its main
    repo, so every scratch worktree of one repo is the same project. Cached per folder."""

    def __init__(self, ceilings, skip=()):
        self.ceilings = sorted({str(Path(c)) for c in ceilings if c}, key=len)
        self.skip = [str(Path(s)) for s in skip if s]
        self._cache = {}

    def _ceiling(self, d):
        return next((c for c in self.ceilings if d.startswith(c.rstrip("/") + "/")), None)

    @staticmethod
    def _main_repo(gitfile):
        try:
            with open(gitfile, "r", encoding="utf-8", errors="replace") as f:
                line = f.read(2048).strip()
        except OSError:
            return None
        m = re.match(r"gitdir:\s*(.+)", line)
        if not m or "/.git/worktrees/" not in m.group(1):
            return None
        return m.group(1).split("/.git/worktrees/")[0]

    def of(self, path, is_dir=False):
        d = os.path.normpath(path if is_dir else os.path.dirname(path))
        top = self._ceiling(d)
        if top is None:
            return None
        chain, found, cur = [], None, d
        while cur.startswith(top.rstrip("/") + "/"):
            if cur in self._cache:
                found = self._cache[cur]
                break
            chain.append(cur)
            git = os.path.join(cur, ".git")
            if os.path.isdir(git):
                found = cur
                break
            if os.path.isfile(git):
                found = self._main_repo(git) or cur
                break
            if os.path.isdir(os.path.join(cur, ".obsidian")):
                found = cur
                break
            cur = os.path.dirname(cur)
        if found and any(found == s or found.startswith(s.rstrip("/") + "/") for s in self.skip):
            found = None
        for c in chain:
            self._cache[c] = found
        return found


_GENERIC_ROOT_NAMES = {"notes", "src", "app", "code", "repo", "project", "projects", "workspace", "vault", "main", "wt"}


def root_token(root):
    """A clustering word for a project folder: '@hermesmobile', or '@palace-notes' for a generic name."""
    p = Path(root)
    name = p.name.lower()
    if name in _GENERIC_ROOT_NAMES and p.parent.name:
        name = p.parent.name.lower() + "-" + name
    return "@" + re.sub(r"[^a-z0-9-]+", "", name)


def add_activity(env, con, chats, roots):
    """Read each chat's tool calls once, and fold the project folders it worked in into its topic words."""
    for c in chats:
        if c.activity is not None:
            continue
        c.activity = chat_activity(con, c.ids)
        weights = Counter()
        for p in c.activity.wrote:
            r = roots.of(p)
            if r:
                weights[r] += 3
        for d, n in c.activity.dirs.items():
            r = roots.of(d, is_dir=True)
            if r:
                weights[r] += n
        if c.cwd:
            r = roots.of(_abs(c.cwd) or "/", is_dir=True)
            if r:
                weights[r] += 1
        c.roots = Counter({r: w for r, w in weights.items() if not private_path(r + "/x")})
        toks = {root_token(r) for r, w in c.roots.items() if w >= 2}
        c.terms |= toks
        c.title_terms |= toks


# ---------- clustering ----------
class Cluster:
    __slots__ = ("terms", "chats", "days", "score")

    def __init__(self, terms_, chats, days, score):
        self.terms, self.chats, self.days, self.score = set(terms_), list(chats), days, score

    @property
    def keys(self):
        return {c.key for c in self.chats}

    @property
    def fp(self):
        return bridge_manage.topic_fp(self.terms)


def generic_terms(history, window):
    """Words too common across his longer history to name a topic: in many chats overall, and not concentrated
    in the recent window (a topic he came back to recently is bursty). Needs a history longer than the window."""
    if len(history) < 2 * max(len(window), 1):
        return set()
    n = len(history)
    df_all = Counter(t for c in history for t in c.terms)
    df_win = Counter(t for c in window for t in c.terms)
    return {t for t, k in df_all.items() if k >= max(8, 0.06 * n) and df_win.get(t, 0) / k < 0.5}


def clusters(chats, min_chats=None, min_days=None, generic=None):
    """Topics that recur: a word (or words that travel together) named in >= 2 chat titles, shared by
    >= min_chats chats across >= min_days days, and not so common that it names nothing. A project folder the
    chats worked in ('@repo') counts as a title word, and may be shared more widely. Best first."""
    min_chats = MIN_CHATS if min_chats is None else min_chats
    min_days = MIN_DAYS if min_days is None else min_days
    generic = generic or set()
    n = len(chats)
    if n < min_chats:
        return []
    df = Counter(t for c in chats for t in c.terms)
    titled = Counter(t for c in chats for t in c.title_terms)
    cap = max(min_chats + 3, int(0.2 * n))
    cap_root = max(min_chats + 3, int(0.5 * n))
    by_members = {}
    for t, k in df.items():
        if min_chats <= k <= (cap_root if t.startswith("@") else cap) and titled[t] >= 2 and t not in generic:
            members = frozenset(i for i, c in enumerate(chats) if t in c.terms)
            by_members.setdefault(members, set()).add(t)
    groups = []
    for members, words in sorted(by_members.items(), key=lambda kv: (-len(kv[0]), sorted(kv[1]))):
        for g in groups:
            if len(g[0] & members) / len(g[0] | members) >= 0.6:
                g[0].update(members)
                g[1].update(words)
                break
        else:
            groups.append((set(members), set(words)))
    out = []
    for members, words in groups:
        days = set().union(*(chats[i].days for i in members))
        if len(members) < min_chats or len(days) < min_days:
            continue
        words = set(sorted(words, key=lambda t: (df[t], t))[:6])  # the rarest words name the topic
        weight = sum(math.log(n / df[t]) for t in words) / len(words)
        bonus = 1.25 if any(t.startswith("@") for t in words) else 1.0  # a shared folder is strong evidence
        score = len(members) * max(weight, 0.05) * (1 + 0.15 * (len(words) - 1)) * (1 + 0.1 * len(days)) * bonus
        ordered = sorted((chats[i] for i in members), key=lambda c: -c.last)
        out.append(Cluster(words, ordered, len(days), score))
    return sorted(out, key=lambda c: (-c.score, sorted(c.terms)))


def dismissed_match(cluster, dismissed):
    """True when he already dismissed this topic: the same words, or mostly the same chats."""
    keys = cluster.keys
    for d in dismissed:
        if d.get("terms") and jaccard(cluster.terms, d["terms"]) >= 0.5:
            return True
        chats = d.get("chats") or set()
        if chats and len(keys & chats) * 2 >= max(1, len(keys)):
            return True
    return False


def covering_project(cluster_terms, projects, views=None):
    """The id of an existing project this topic already is: judged by its title and summary words, and (with
    `views`) by the folders its chats worked in and the words Hermes filed it under."""
    cluster_terms = set(cluster_terms)
    for p in projects:
        title = terms(p.get("title") or "")
        hit = cluster_terms & (title | terms(p.get("summary") or ""))
        if hit and ((title and title <= cluster_terms) or len(hit) >= 2 or hit == cluster_terms):
            return p.get("id")
    for v in views or ():
        if cluster_terms & v.root_tokens:
            return v.id
        if v.meta_terms and jaccard(cluster_terms, v.meta_terms) >= 0.5:
            return v.id
    return None


def near_duplicate(title, projects):
    """The id of a project whose title says the same thing ("Cron fleet reliability" and "Cron fleet health"):
    two shared title words, or one title inside the other."""
    t = terms(title)
    if not t:
        return None
    for p in projects:
        pt = terms(p.get("title") or "")
        shared = t & pt
        if not shared or not pt:
            continue
        if len(shared) >= 2 or t <= pt or pt <= t or jaccard(t, pt) >= 0.5:
            return p.get("id")
    return None


def related(source, chats, limit=MAX_RELATED):
    """Other chats most likely about the same work as `source`, by shared distinctive words and folders."""
    n = max(len(chats) + 1, 2)
    df = Counter(t for c in chats for t in c.terms)
    scored = []
    for c in chats:
        if c.key == source.key:
            continue
        shared = source.terms & c.terms
        weight = sum(math.log(n / max(df[t], 1)) for t in shared)
        if len(shared) >= 2 or (shared and weight >= math.log(n / 2)):
            scored.append((weight, c.last, c))
    return [c for _, _, c in sorted(scored, key=lambda x: (-x[0], -x[1]))[:limit]]


# ---------- files ----------
_SECRET_PATTERNS = [re.compile(p) for p in (
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----",
    r"\b(?:sk|rk)-(?:proj-|ant-|live-)?[A-Za-z0-9_-]{20,}",
    r"\bgh[pousr]_[A-Za-z0-9]{30,}", r"\bgithub_pat_[A-Za-z0-9_]{30,}",
    r"\bxox[abprs]-[A-Za-z0-9-]{10,}", r"\bAKIA[0-9A-Z]{16}\b", r"\bAIza[0-9A-Za-z_-]{30,}",
    r"(?m)^\s*(?:export\s+)?[A-Za-z0-9_]*(?:API_KEY|SECRET|TOKEN|PASSWORD|PASSWD)[A-Za-z0-9_]*\s*[=:]\s*['\"]?[^\s'\"]{8,}",
)]


def looks_secret(text):
    return any(p.search(text or "") for p in _SECRET_PATTERNS)


def redact(text):
    for p in _SECRET_PATTERNS:
        text = p.sub("[redacted]", text)
    return text


def _private_dir(real, roots):
    """True when a folder between the allowed root and the file is a journal, health, daily or private one (judged
    below the root: /private/var on macOS is not a private folder)."""
    for root in roots:
        try:
            base = Path(root).resolve()
        except OSError:
            continue
        if base in real.parents:
            return any(part.lower() in PRIVATE_DIRS for part in real.relative_to(base).parts[:-1])
    return False


def read_file(path, roots, excluded=()):
    """(Path, bytes) for a file a chat wrote, named or worked next to, or None: inside the allowed roots, a known
    type, not a credential (bridge_transcript.safe_file), not under an excluded folder (the bridge's own state,
    scratch, a private bot's home) or a private-named one, under the size cap, and no secret inside a text file."""
    real = transcript.safe_file(str(path), roots)
    if real is None:
        return None
    for ex in excluded:
        try:
            base = Path(ex).resolve()
        except OSError:
            continue
        if real == base or base in real.parents:
            return None
    if private_path(real) or _private_dir(real, roots):
        return None  # a money or private bot's folder, or a journal, health, daily or private one
    try:
        size = real.stat().st_size
        if size <= 0 or size > MAX_FILE_BYTES:
            return None
        data = real.read_bytes()
    except OSError:
        return None
    if len(data) > MAX_FILE_BYTES:
        return None
    try:
        text = data[:512 * 1024].decode("utf-8")
    except UnicodeDecodeError:
        text = None
    if text is not None and looks_secret(text):
        return None
    return real, data


def candidate_files(entries, roots, limit=MAX_FILE_CANDIDATES, excluded=()):
    """Files the chats attached, made or named, newest mention first: [(path, size, chat_key)].
    `entries` are (chat_key, role, text) in transcript order."""
    seen, out = set(), []
    for key, role, text in reversed(list(entries)):
        found = list(transcript._marker_paths(text)) + list(transcript.mentioned_paths(text))
        for raw in found:
            if len(out) >= limit:
                return out
            raw = (raw or "").strip()
            if raw.startswith("~"):
                raw = str(Path.home()) + raw[1:]
            if not raw.startswith("/") or raw in seen:
                continue
            seen.add(raw)
            got = read_file(raw, roots, excluded)
            if got is None:
                continue
            real, data = got
            if str(real) in seen and str(real) != raw:
                continue
            seen.add(str(real))
            out.append((str(real), len(data), key))
    return out


class Candidate(tuple):
    """(path, size, chat_key, why, root): `why` is wrote, repo, named or vault."""
    __slots__ = ()

    def __new__(cls, path, size, key, why, root=None):
        return tuple.__new__(cls, (path, size, key, why, root))

    path, size, key, why, root = (property(lambda s, i=i: s[i]) for i in range(5))


def _vault_notes(vaults, excluded=()):
    """[(path, name_terms, content_terms)] for the vault notes a project may use: Markdown, not in a private or
    dated folder (daily, journal, health, ...), not named for a private topic, not a dot-folder."""
    out = []
    for vault in vaults:
        base = Path(vault)
        if not base.is_dir():
            continue
        for dirpath, dirnames, filenames in os.walk(base):
            rel = Path(dirpath).relative_to(base)
            if len(rel.parts) >= 3:
                dirnames[:] = []
            dirnames[:] = sorted(d for d in dirnames if not d.startswith(".") and d.lower() not in PRIVATE_DIRS
                                 and not (_name_parts(d) & MONEY_PARTS))
            for name in sorted(filenames):
                if not name.endswith(".md") or name.startswith(".") or (_name_parts(name[:-3]) & MONEY_PARTS):
                    continue
                path = Path(dirpath) / name
                if any(str(path).startswith(str(Path(ex)).rstrip("/") + "/") for ex in excluded):
                    continue
                try:
                    with open(path, "r", encoding="utf-8", errors="replace") as f:
                        head = f.read(4096)
                except OSError:
                    continue
                if sum(1 for w in re.findall(r"[a-z]+", head.lower()) if w in MONEY_TEXT) >= MONEY_TEXT_HITS:
                    continue  # a note about trading or money: never pooled into another project
                out.append((str(path), terms(name[:-3].replace("-", " ").replace("_", " ")), terms(head)))
                if len(out) >= MAX_VAULT_SCAN:
                    return out
    return out


def vault_matches(notes, topic, limit=MAX_VAULT_NOTES):
    """The notes most about this topic: named for it, or full of its words."""
    topic = {t for t in topic if not t.startswith("@")}
    if not topic:
        return []
    scored = []
    for path, name_t, body_t in notes:
        name_hit, body_hit = name_t & topic, body_t & topic
        ok = (name_hit and (len(name_hit) * 2 >= len(name_t) or len(body_hit) >= 3)) or len(body_hit) >= 4
        if ok:
            scored.append((3 * len(name_hit) + len(body_hit), path))
    return [p for _, p in sorted(scored, key=lambda x: (-x[0], x[1]))[:limit]]


def gather_files(env, chats, bodies, topic, limit=MAX_FILE_CANDIDATES):
    """Every file this work could use, best first: what the chats wrote or edited (newest first), the key docs
    of the repos they worked in, what they named, and matching vault notes. Each passes read_file."""
    roots, excluded = env.file_roots(), _env(env, "excluded_roots", [])
    out, seen = [], set()

    def take(raw, key, why, root=None):
        if len(out) >= limit or not raw:
            return
        got = read_file(raw, roots, excluded)
        if got is None:
            return
        real, data = got
        if str(real) in seen:
            return
        seen.add(str(real))
        out.append(Candidate(str(real), len(data), key, why, root))

    chats = sorted(chats, key=lambda c: -c.last)
    for c in chats:
        for p, _ in sorted((c.activity.wrote.items() if c.activity else []), key=lambda kv: -kv[1])[:12]:
            take(p, c.key, "wrote")
    weights = Counter()
    owner = {}
    for c in chats:
        for r, w in c.roots.items():
            weights[r] += w
            owner.setdefault(r, c.key)
    for r, _ in weights.most_common(2):
        for doc in REPO_DOCS:
            take(os.path.join(r, doc), owner[r], "repo", r)
    for p, _, key in candidate_files([(c.key, role, text) for c in chats for role, text in bodies.get(c.key) or []],
                                     roots, limit=limit, excluded=excluded):
        take(p, key, "named")
    vaults = _env(env, "vault_roots", [])
    if vaults and chats:
        for p in vault_matches(_vault_notes(vaults, excluded), topic):
            take(p, chats[0].key, "vault")
    return out


def file_name(path):
    name = os.path.basename(path).strip()
    name = "".join(ch for ch in name if ch.isprintable() and ch not in "/\\")
    while name.startswith("."):
        name = name[1:]
    if not name:
        return "file.txt"
    if len(name) > 120:
        stem_, ext = os.path.splitext(name)
        name = stem_[:120 - len(ext)] + ext
    return name


# ---------- drafting ----------
SYSTEM = """You turn a person's chats with their AI agent (Hermes) into a project page in their phone app.
Reply with one JSON object only, matching the schema. No prose around it.

Write for the agent that will work in this project later. His style: short sentences, active voice, spartan,
plain words. Never use em dashes or en dashes. No filler, no hype, no first person.

Fields:
- is_project: true when these chats are one ongoing piece of work with a goal (build, research, plan, decide,
  fix something over time). False for routines or chats that only share a word (daily journal entries,
  check-ins, status pings, unrelated one-off questions).
- reason: one short sentence on why.
- existing: the id of a listed existing project when these chats are plainly ongoing work on that exact
  project, else "".
- title: 2 to 5 words, no quotes, no trailing punctuation.
- summary: 1 to 2 sentences: what it is and where it stands now.
- rules: the hard constraints he set or the work showed, 0 to 8 lines, each starting with "- " and with
  "Never", "Always", "Don't", "Only" or "Ask before": privacy, what not to touch, accounts and money, what to
  verify before calling it done, where things must not go. Only what the chats support. "" when none.
- instructions: how Hermes should work in this project. 4 to 8 lines, each starting with "- ". Goals, how he
  likes it done, tools, where things live. Never repeat a rule here.
- context: markdown with the sections "## What was built", "## Decisions", "## Current state" and
  "## Next steps", each a short bullet list. Concrete names, paths, numbers and dates from the chats.
  Nothing invented. Never copy keys, tokens or passwords.
- files: up to 8 paths copied exactly from the candidate file list that matter for this project. Only paths
  from that list. [] when none.
- chats: the numbers of the chats that belong to this project."""

FORMAT = {"type": "json_schema", "json_schema": {"name": "project_draft", "strict": True, "schema": {
    "type": "object", "additionalProperties": False,
    "required": ["is_project", "reason", "existing", "title", "summary", "rules", "instructions", "context", "files",
                 "chats"],
    "properties": {
        "is_project": {"type": "boolean"}, "reason": {"type": "string"}, "existing": {"type": "string"},
        "title": {"type": "string"}, "summary": {"type": "string"}, "rules": {"type": "string"},
        "instructions": {"type": "string"},
        "context": {"type": "string"}, "files": {"type": "array", "items": {"type": "string"}},
        "chats": {"type": "array", "items": {"type": "integer"}}}}}}


def _clip(text, limit):
    text = " ".join((text or "").split())
    return text if len(text) <= limit else text[:limit - 1].rstrip() + "…"


def excerpt(bodies, budget):
    """A chat in its own words within `budget` characters: how it started, then its latest turns. His turns
    are what he typed (harness walls and the bridge's appended notes dropped)."""
    msgs = []
    for r, t in bodies:
        if r == "user":
            t = person_message(t)
        if r in ("user", "assistant") and t and t.strip():
            msgs.append((r, t))
    if not msgs:
        return ""
    head = [m for m in msgs if m[0] == "user"][:2]
    tail = msgs[-6:]
    picked, seen = [], set()
    for m in head + tail:
        if id(m) not in seen:
            seen.add(id(m))
            picked.append(m)
    per = max(200, budget // max(len(picked), 1))
    lines = ["%s: %s" % ("He" if r == "user" else "Hermes", _clip(redact(t), per)) for r, t in picked]
    out = "\n".join(lines)
    return out[:budget]


_RULE_HINT = re.compile(r"(?i)\b(never|always|don'?t|do not|must not|mustn'?t|make sure|only ever|avoid|no more|"
                        r"stop (?:doing|using)|ask (?:me )?before|without asking)\b")


def rule_hints(bodies_list, limit=10):
    """Sentences in his own messages that sound like a rule ("never push to main"), anywhere in the chats, so a
    rule said mid-chat isn't lost to the excerpt's head-and-tail cut."""
    out, seen = [], set()
    for bodies in bodies_list:
        for role, text in bodies:
            if role != "user":
                continue
            for sentence in re.split(r"(?<=[.!?])\s+|\n+", person_words(text)):
                s = " ".join(sentence.split())
                if 12 <= len(s) <= 220 and _RULE_HINT.search(s):
                    k = s.lower()
                    if k not in seen:
                        seen.add(k)
                        out.append(redact(s))
                        if len(out) >= limit:
                            return out
    return out


def _file_lines(files):
    home = str(Path.home())
    tags = {"wrote": "the chats wrote or edited it", "repo": "repo doc", "named": "named in a chat", "vault": "vault note"}
    return ["- %s (%s, %s)" % ("~" + f[0][len(home):] if f[0].startswith(home + "/") else f[0], _size(f[1]),
                                tags.get(f[3] if len(f) > 3 else "named", "named in a chat")) for f in files] or ["- none"]


def build_prompt(chats, bodies, files, projects, explicit, current=None, known=0, stated=""):
    """`current` (refresh): the project's page as it stands; chats [1..known] are already in it."""
    budget = max(1500, PROMPT_BUDGET // max(len(chats), 1))
    lines = []
    if current is not None:
        lines.append("This project already exists and he came back to it. Update its page from the chats below: keep "
                     "what still holds, add what changed, drop what they made wrong. Set is_project true and "
                     "existing \"\". `chats`: the numbers of the chats below that belong to this project%s."
                     % (" (chats 1 to %d already do)" % known if known else ""))
        lines.append("")
        lines.append("The page now:")
        lines.append("Title: %s" % _clip(current.get("title") or "", 120))
        lines.append("Summary: %s" % _clip(current.get("summary") or "", 400))
        for name in ("rules", "instructions"):
            lines.append("%s:" % name.capitalize())
            lines.append((current.get(name) or "").strip()[:1800] or "(none)")
        lines.append("Context.md:")
        lines.append((current.get("context") or "").strip()[:3000] or "(none)")
    elif explicit:
        lines.append("He asked to make chat [1] a project, so it is one: set is_project true and include chat 1. "
                     "Chats 2 and up may be related; include them only when they are the same work.")
    else:
        lines.append("Hermes noticed he kept coming back to this topic. Decide whether it is a project.")
    if stated:
        lines.append("")
        lines.append("Rules he stated for this project (keep every one in `rules`):")
        lines.append(stated.strip()[:1200])
    hints = rule_hints([bodies.get(c.key) or [] for c in chats])
    if hints:
        lines.append("")
        lines.append("Things he said in these chats that may be rules (use the ones that hold for the whole project):")
        lines += ["- " + h for h in hints]
    if current is None:
        lines.append("")
        lines.append("Existing projects (id: title):")
        lines += ["- %s: %s" % (p["id"], _clip(p.get("title") or "", 80)) for p in projects[:40]] or ["- none"]
    lines.append("")
    lines.append("Candidate files (path, size, why):")
    lines += _file_lines(files)
    lines.append("")
    lines.append("Chats:")
    for i, c in enumerate(chats, 1):
        days = ", ".join(sorted(c.days)[-6:])
        lines.append("[%d] bot %s, \"%s\", active %s" % (i, c.profile, _clip(c.title or "Untitled", 90), days))
        lines.append(excerpt(bodies.get(c.key) or [], budget))
        lines.append("")
    return "\n".join(lines)


def _size(n):
    return "%d B" % n if n < 1024 else ("%.0f KB" % (n / 1024) if n < 1024 * 1024 else "%.1f MB" % (n / 1048576))


_DASHES = re.compile(r"\s*[\u2014\u2013]\s*")
_CONTROL = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")


def clean(text, limit, multiline=False, max_bytes=None):
    if not isinstance(text, str):
        return ""
    text = _CONTROL.sub("", text.replace("\r\n", "\n"))
    text = _DASHES.sub(", ", text)
    text = redact(text)
    if not multiline:
        text = " ".join(text.split())
    else:
        text = "\n".join(line.rstrip() for line in text.strip().splitlines())
        text = re.sub(r"\n{3,}", "\n\n", text)
    if len(text) > limit:
        cut = text[:limit]
        text = (cut.rsplit("\n", 1)[0] if multiline and "\n" in cut else cut.rstrip()).rstrip()
    if max_bytes is not None:
        while len(text.encode("utf-8")) > max_bytes:
            text = text[:-max(1, (len(text.encode("utf-8")) - max_bytes) // 4)]
    return text.strip()


def _json_object(text):
    if not isinstance(text, str):
        return None
    start, end = text.find("{"), text.rfind("}")
    if start < 0 or end <= start:
        return None
    try:
        obj = json.loads(text[start:end + 1])
    except ValueError:
        return None
    return obj if isinstance(obj, dict) else None


def _norm_line(line):
    return re.sub(r"[^a-z0-9 ]+", "", line.lower().lstrip("-*• ").strip()).strip()


def _bullets(text):
    """A list as "- " lines: model text split into lines, bullets kept, blank and heading lines dropped."""
    out = []
    for line in (text or "").splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        out.append(s if s.startswith("- ") else "- " + s.lstrip("-*• ").strip())
    return out


def merge_rules(*texts):
    """Rule lines from several sources, each once, in order."""
    out, seen = [], set()
    for text in texts:
        for line in _bullets(text):
            k = _norm_line(line)
            if k and k not in seen:
                seen.add(k)
                out.append(line)
    return "\n".join(out)


def parse_draft(text, n_chats, files, explicit=False):
    """The model's JSON as a checked draft: texts cleaned and capped, chats as 0-based indexes within range,
    files only from the candidates, rules kept apart from instructions (a line in both stays a rule). None when
    nothing usable came back."""
    obj = _json_object(text)
    if obj is None:
        return None
    title = clean(obj.get("title"), TITLE_MAX, max_bytes=bridge_manage.TITLE_MAX).strip(" .\"'")
    summary = clean(obj.get("summary"), SUMMARY_MAX, max_bytes=bridge_manage.SUMMARY_MAX)
    if not title:
        return None
    by_path = {f[0]: f for f in files}
    home = str(Path.home())
    picked = []
    named = obj.get("files")
    for raw in named if isinstance(named, list) else []:
        if not isinstance(raw, str):
            continue
        p = raw.strip().strip("`\"'")
        if p.startswith("~"):
            p = home + p[1:]
        if p in by_path and by_path[p] not in picked:
            picked.append(by_path[p])
        if len(picked) >= MAX_FILES:
            break
    idx = []
    chosen = obj.get("chats")
    for n in chosen if isinstance(chosen, list) else []:
        if type(n) is int and 1 <= n <= n_chats and n - 1 not in idx:
            idx.append(n - 1)
    if explicit and 0 not in idx:
        idx.insert(0, 0)
    said = obj.get("rules")
    rules = clean(merge_rules(said if isinstance(said, str) else ""), RULES_MAX,
                  multiline=True, max_bytes=bridge_workspaces.MAX_RULES_BYTES)
    ruled = {_norm_line(r) for r in rules.splitlines()}
    instructions = clean(obj.get("instructions"), INSTRUCTIONS_MAX, multiline=True,
                         max_bytes=bridge_workspaces.MAX_INSTRUCTIONS_BYTES)
    instructions = "\n".join(line for line in instructions.splitlines() if _norm_line(line) not in ruled or not line.strip())
    return {"is_project": bool(obj.get("is_project")) or explicit,
            "reason": clean(obj.get("reason"), 200),
            "existing": existing.strip() if isinstance(existing := obj.get("existing"), str) else "",
            "title": title, "summary": summary, "rules": rules, "instructions": instructions.strip(),
            "context": clean(obj.get("context"), CONTEXT_MAX, multiline=True, max_bytes=CONTEXT_FILE_BYTES),
            "files": picked, "chats": sorted(idx)}


_DRAFT = r"""
import json, os, sys
try:
    from hermes_cli.config import load_env
    for k, v in (load_env() or {}).items():
        os.environ.setdefault(k, v)
except Exception:
    pass
req = json.loads(sys.stdin.read())
try:
    from agent.auxiliary_client import call_llm, extract_content_or_reasoning
    kw = dict(task="project_drafting", messages=[{"role": "system", "content": req["system"]},
              {"role": "user", "content": req["user"]}], max_tokens=req["max_tokens"], temperature=None,
              timeout=req["timeout"], reasoning_config={"enabled": False})
    if req.get("format"):
        kw["extra_body"] = {"response_format": req["format"]}
    print(json.dumps({"text": extract_content_or_reasoning(call_llm(**kw)) or ""}))
except Exception as e:
    print(json.dumps({"error": type(e).__name__}))
"""


def llm_call(home, system, user, timeout=150, python=None):
    """One auxiliary LLM call with this bot's own config and keys (auxiliary.project_drafting picks the route;
    unset, Hermes uses the bot's main model). In a child process, so a provider SDK never loads into the bridge.
    Returns the reply text, or None."""
    try:
        import hermes_cli
        cwd = str(Path(hermes_cli.__file__).resolve().parents[1])
    except Exception:
        cwd = None
    env = {**os.environ, "HERMES_HOME": str(home)}
    payload = json.dumps({"system": system, "user": user, "max_tokens": 4000, "timeout": timeout, "format": FORMAT})
    try:
        done = subprocess.run([python or sys.executable, "-c", _DRAFT], input=payload, capture_output=True, text=True,
                              timeout=timeout + 60, env=env, cwd=cwd)
    except (OSError, subprocess.SubprocessError):
        return None
    for line in reversed((done.stdout or "").strip().splitlines()):
        try:
            out = json.loads(line)
        except ValueError:
            continue
        if isinstance(out, dict):
            return out.get("text") or None
    return None


# ---------- applying a draft ----------
def _sha(text):
    return hashlib.sha256((text or "").encode("utf-8")).hexdigest()


def _b64(data):
    return base64.b64encode(data).decode("ascii")


def _project_row(m, pid):
    return next((p for p in m.managed_projects() if p["id"] == pid), None)


def _today(env):
    return time.strftime("%Y-%m-%d", time.localtime(env.now()))


def _home_path(p):
    home = str(Path.home())
    return "~" + p[len(home):] if p.startswith(home + "/") else p


def key_paths(chats, files):
    """Where this work lives, from what the chats really did: their project folders, then the files kept."""
    weights = Counter()
    for c in chats:
        for r, w in c.roots.items():
            weights[r] += w
    lines = ["- %s (%s)" % (_home_path(r), "vault" if os.path.isdir(os.path.join(r, ".obsidian")) else "repo")
             for r, _ in weights.most_common(4)]
    for f in files[:8]:
        why = f[3] if len(f) > 3 else "named"
        lines.append("- %s (%s)" % (_home_path(f[0]), {"wrote": "edited", "repo": "repo doc", "vault": "vault note"}
                                    .get(why, "named")))
    return lines


def _fit(sections, limit=CONTEXT_FILE_BYTES):
    """Join sections (title, [lines]) into markdown under `limit` bytes: trailing sections lose lines first."""
    secs = [(t, list(ls)) for t, ls in sections if ls]
    while True:
        out = "\n\n".join(((t + "\n") if t else "") + "\n".join(ls) for t, ls in secs).strip() + "\n"
        if len(out.encode("utf-8")) <= limit or not secs:
            return out
        for i in range(len(secs) - 1, -1, -1):
            if len(secs[i][1]) > 1 or i == 0:
                secs[i][1].pop()
                if not secs[i][1]:
                    secs.pop(i)
                break


def compose_context(draft, chats, files, suggestions=()):
    """Context.md: what it is, what was built, decisions, current state, next steps (the model's), then key paths
    and the chats (the bridge's, from what really happened). Always under the context-file cap."""
    body = [line for line in (draft.get("context") or "").splitlines()]
    while body and not body[-1].strip():
        body.pop()
    sections = [("# " + draft["title"], [draft["summary"]] if draft.get("summary") else ["Made by Hermes from your chats."])]
    if body:
        sections.append(("", body))
    keys = key_paths(chats, files)
    if keys:
        sections.append(("## Key paths", keys))
    shown = sorted(chats, key=lambda c: -c.last)[:12]
    if shown:
        sections.append(("## Chats", ["- %s: %s" % (max(c.days) if c.days else _day(c.last), _clip(c.title or "Untitled", 80))
                                      for c in shown]))
    if suggestions:
        sections.append(("## Hermes suggests", list(suggestions)[:12]))
    return _fit(sections)


def _fresh_lines(new_text, current_text):
    have = {_norm_line(x) for x in (current_text or "").splitlines()}
    return [x for x in _bullets(new_text) if _norm_line(x) and _norm_line(x) not in have]


def suggest_append(current, lines, day):
    """His own Context.md plus a dated "Hermes suggests" section of the lines it doesn't say yet, or None."""
    fresh = _fresh_lines("\n".join(lines), current)
    if not fresh:
        return None
    head = "\n\n## Hermes suggests (%s)\n" % day
    while fresh:
        text = current.rstrip("\n") + head + "\n".join(fresh) + "\n"
        if len(text.encode("utf-8")) <= CONTEXT_FILE_BYTES:
            return text
        fresh.pop()
    return None


def apply_draft(env, draft, chats, origin, topic_terms, target=None, existing=None, files=None, linked_now=0):
    """Create or update the project for these chats. Idempotent: a chat already in a project Hermes made updates
    that project. What Hermes wrote is replaced only while it is still exactly what Hermes wrote (by hash); what he
    edited stays, and a refresh adds a dated "Hermes suggests" section to Context.md instead. A project he made
    himself only gets the chats linked and their files kept as artifacts.
    Returns {"project_id", "action", "title", "chats", "files", "instructions", "rules", "context"}."""
    m, store = env.manage(), env.store()
    metas = {x["id"]: x for x in m.all_meta()}
    links = store.chat_links()
    action = "updated" if target else None
    if target is None:
        for c in chats:
            pid = links.get(c.key)
            if pid in metas and metas[pid]["state"] != "dismissed":
                target, action = pid, "updated"
                break
    if target is None and existing:
        target, action = existing, "updated"
    if target is None:
        made = m.create_project(draft["title"], draft["summary"] or None, None, env.catalog_ids())
        target, action = made["id"], "created"
    meta = metas.get(target)
    ours = action == "created" or (meta is not None and meta["state"] != "dismissed")
    if not ours:
        action = "linked"
    written = dict(meta["written"]) if meta else {}
    changed = []
    if action == "created":
        written.update(title=_sha(draft["title"]), summary=_sha(draft["summary"] or ""))
    elif ours:
        row = _project_row(m, target)
        body = {}
        if row and _sha(row["title"]) == written.get("title") and row["title"] != draft["title"]:
            body["title"] = draft["title"]
        if row and _sha(row.get("summary") or "") == written.get("summary") and (row.get("summary") or "") != draft["summary"]:
            body["summary"] = draft["summary"]
        if body:
            m.update_project(target, body)
            written.update({k: _sha(v) for k, v in body.items()})
            changed += sorted(body)

    linked, fresh = link_chats(env, store, target, chats, links)
    new = len(fresh) + linked_now
    keys = {c.key for c in linked}
    keys |= set(meta["chats"]) if meta else set()

    picked = list(draft["files"]) if files is None else list(files)
    instructions = rules = context = False
    suggestions = []
    if ours:
        detail = store.detail(target)
        for field, save, label in (("instructions", store.save_instructions, "Instruction"),
                                   ("rules", store.save_rules, "Rule")):
            want_text = draft.get(field) or ""
            if not want_text:
                continue
            current = detail.get(field) or ""
            # Hermes's own text (or a field it never wrote) is replaced; text he wrote, or a field he cleared, stays.
            if (not current and field not in written) or _sha(current) == written.get(field):
                if current != want_text:
                    save(target, want_text)
                    changed.append(field)
                written[field] = _sha(want_text)
                if field == "instructions":
                    instructions = True
                else:
                    rules = True
            else:  # he edited it: suggest, never overwrite
                suggestions += ["- %s to consider: %s" % (label, x[2:]) for x in _fresh_lines(want_text, current)]
        all_chats = list(linked)
        text = compose_context(draft, all_chats, picked, suggestions)
        data = text.encode("utf-8")
        have = store.file_named(target, CONTEXT_NAME)
        try:
            if have is None and "context" in written:
                pass  # he deleted the Context.md Hermes wrote: it stays deleted
            elif have is None:
                store.add_file(target, CONTEXT_NAME, _b64(data))
                written["context"] = hashlib.sha256(data).hexdigest()
                context = True
                changed.append("context")
            elif have[1] == written.get("context"):
                if have[1] != hashlib.sha256(data).hexdigest():
                    store.put_file(target, have[0], text, have[1])
                    changed.append("context")
                written["context"] = hashlib.sha256(data).hexdigest()
                context = True
            else:
                current = store.get_file(target, have[0])["content"]
                extra = _bullets(draft.get("context") or "") + suggestions
                grown = suggest_append(current, extra, _today(env))
                if grown is not None:
                    store.put_file(target, have[0], grown, have[1])
                    changed.append("suggestions")
        except WorkspaceError as e:
            env.log("autoprojects: context file for %s not saved (%s)" % (target, e.code))

    # A project he made himself only gets the chats: its files stay the ones he chose.
    copied = _copy_files(env, store, target, picked, linked, context_files=True, written=written) if ours else 0
    if ours:
        state = "spotted" if origin == "spotted" else "kept"
        days = len(set().union(*(c.days for c in chats))) if chats else 0
        m.save_meta(target, origin if not meta else meta["origin"], meta["state"] if meta else state,
                    set(meta["terms"] if meta else ()) | set(topic_terms), keys, written,
                    max(days, meta["days"] if meta else 0))
    if action != "created" and (new or copied or changed):
        m.mark_grown(target, {"chats": new, "files": copied,
                              "fields": sorted({"context" if f == "suggestions" else f for f in changed})}, env.now())
    return {"project_id": target, "action": action, "title": draft["title"], "chats": new if action != "created" else len(linked),
            "files": copied, "instructions": instructions, "rules": rules, "context": context}


def link_chats(env, store, target, chats, links=None):
    """Link chats to a project (one already there is left as it is, title included; one another project holds is
    never moved) and let their bots work in it. Returns (every chat now in it, the ones linked just now)."""
    links = store.chat_links() if links is None else links
    linked, fresh = [], []
    for c in chats:
        if links.get(c.key) == target:
            linked.append(c)
            continue
        if links.get(c.key) is not None:
            continue
        try:
            store.link_chat(target, c.profile, c.sid, c.title or "Chat")
        except WorkspaceError:
            continue  # held by another project a moment ago, or storage full
        links[c.key] = target
        linked.append(c)
        fresh.append(c)
    if fresh:
        revision, stored = store.assignment(target)
        eligible = set(env.eligible(target))
        want = sorted(set(stored) | {c.profile for c in fresh if c.profile in eligible})
        if want != stored:
            try:
                store.set_assignment(target, want, revision, sorted(eligible))
            except WorkspaceError as e:
                env.log("autoprojects: assignment for %s not saved (%s)" % (target, getattr(e, "kind", None) or e.code))
    return linked, fresh


def _context_rank(f):
    """Which small text files become context files first: vault notes, then repo docs, then what the chats wrote."""
    why = f[3] if len(f) > 3 else "named"
    name = os.path.basename(f[0])
    order = {"vault": 0, "repo": 1, "wrote": 2, "named": 3}.get(why, 3)
    return (order, REPO_DOCS.index(name) if why == "repo" and name in REPO_DOCS else 0)


def _copy_files(env, store, project, picked, linked, context_files=True, written=None):
    """Small text files become context files while there's room (only in projects Hermes made: a project he set
    up keeps exactly the context files he chose); the rest are kept as the chats' artifacts. A file already kept
    (same name or same bytes) is not kept twice; a context file Hermes added is refreshed while it is still
    exactly what Hermes put there."""
    if not picked or not linked:
        return 0
    roots, excluded = env.file_roots(), _env(env, "excluded_roots", [])
    by_key = {c.key: c for c in linked}
    total = copied = 0
    have = {f["name"].lower(): f for f in store.files_with_sha(project)}
    kept = written.setdefault("files", {}) if written is not None and context_files else {}
    gone = {n for n in kept if n not in have}  # context files Hermes added that he deleted since
    took = written.setdefault("artifacts", []) if written is not None else []  # shas Hermes kept as artifacts
    arts = store.project_artifacts(project) if hasattr(store, "project_artifacts") else []
    art_names, art_shas = {n.lower() for n, _ in arts}, {s for _, s in arts}
    room = max(0, bridge_workspaces.MAX_FILES - len(have)) if context_files else 0
    for f in sorted(picked, key=_context_rank):
        path, key = f[0], f[2]
        got = read_file(path, roots, excluded)
        if got is None:
            continue
        real, data = got
        if total + len(data) > MAX_FILES_BYTES:
            break
        sha = hashlib.sha256(data).hexdigest()
        name = file_name(str(real))
        why = f[3] if len(f) > 3 else "named"
        root = f[4] if len(f) > 4 else None
        small_text = os.path.splitext(name)[1].lower() in CONTEXT_EXTS and len(data) <= CONTEXT_FILE_BYTES
        if name.lower() == CONTEXT_NAME.lower():
            name = "notes-" + name
        if name.lower() in gone or sha in took:
            continue  # he removed it after Hermes kept it: never again
        cur = have.get(name.lower())
        if cur is not None:
            if sha != cur["sha"] and kept.get(name.lower()) == cur["sha"] and small_text:
                try:
                    store.put_file(project, cur["id"], data.decode("utf-8"), cur["sha"])
                    kept[name.lower()] = sha
                    copied += 1
                    total += len(data)
                except (WorkspaceError, UnicodeDecodeError):
                    pass
                continue
            if why == "repo" and root:
                name = "%s-%s" % (file_name(root), name)  # README.md from a second repo
                if name.lower() in have:
                    continue
            else:
                continue
        if sha in art_shas or (name.lower() in art_names and not small_text):
            continue
        owner = by_key.get(key) or linked[0]
        try:
            if room and small_text:
                try:
                    store.add_file(project, name, _b64(data))
                    have[name.lower()] = {"id": "", "name": name, "sha": sha}
                    kept[name.lower()] = sha
                    room -= 1
                    copied += 1
                    total += len(data)
                    continue
                except WorkspaceError:
                    pass  # same bytes already there, or not valid for its type: keep it as an artifact
            if store.import_artifact(project, owner.profile, owner.sid, name, data) is not None:
                art_shas.add(sha)
                art_names.add(name.lower())
                took.append(sha)
                del took[:-200]
                copied += 1
                total += len(data)
        except WorkspaceError as e:
            env.log("autoprojects: a file for %s was not kept (%s)" % (project, e.code))
    return copied


# ---------- scanning ----------
def _bodies(env, chats):
    out = {}
    for c in chats:
        try:
            out[c.key] = env.bodies(c.profile, c.sid) or []
        except Exception as e:  # noqa: BLE001
            env.log("autoprojects: transcript unreadable (%s)" % type(e).__name__)
            out[c.key] = []
    return out


def _files(env, chats, bodies, topic=()):
    return gather_files(env, chats, bodies, set(topic))


def _drafting_bot(chats):
    count = Counter(c.profile for c in chats)
    if not count:
        return "default"
    top = max(count.values())
    return "default" if count.get("default") == top else sorted(p for p, k in count.items() if k == top)[0]


def _roots(env):
    return Roots(env.file_roots(), skip=_env(env, "excluded_roots", []))


class Scan:
    """One read of every bot's recent chats, with what each did on the Mac."""

    def __init__(self, env, now, window=WINDOW_DAYS):
        self.history, self.recent, self.roots = [], [], _roots(env)
        since = now - window * 86400
        start_day = _day(since)
        for pid in env.profiles():
            if is_money_bot(pid):
                continue
            con = env.ro(pid)
            if con is None:
                continue
            try:
                mine = []
                for c in list_chats(con, pid, now - HISTORY_DAYS * 86400, limit=MAX_HISTORY):
                    self.history.append(c)
                    days = {d for d in c.days if d >= start_day}
                    if c.last < since or not days:
                        continue
                    c.days = days
                    mine.append(c)
                add_activity(env, con, mine, self.roots)
                self.recent += mine
            finally:
                con.close()
        self.generic = generic_terms(self.history, self.recent)
        self.by_key = {c.key: c for c in self.recent}


# ---------- projects that grow ----------
class ProjectView:
    """What Hermes knows about one existing project for linking chats to it."""
    __slots__ = ("id", "title", "summary", "terms", "title_terms", "meta_terms", "roots", "main_roots", "root_tokens",
                 "chats", "meta", "growth", "declined")

    @property
    def ours(self):
        return self.meta is not None and self.meta["state"] != "dismissed"


def all_projects(env, m):
    """The effective project list (the catalog plus his managed projects), without archived ones."""
    archived = m.archived_projects()
    seen, out = set(), []
    for p in list(env.projects()) + m.managed_projects():
        pid = p.get("id")
        if isinstance(pid, str) and pid not in seen and pid not in archived:
            seen.add(pid)
            out.append(p)
    return out


def project_views(env, m, store, scan, links=None):
    links = store.chat_links() if links is None else links
    metas = {x["id"]: x for x in m.all_meta()}
    growth = m.all_growth()
    held = {}
    for key, pid in links.items():
        held.setdefault(pid, []).append(key)
    out = []
    for p in all_projects(env, m):
        if p.get("hermes"):
            continue  # Hermes's own projects own their chats by folder
        meta = metas.get(p["id"])
        if meta and meta["state"] == "dismissed":
            continue
        v = ProjectView()
        v.id, v.title, v.summary = p["id"], p.get("title") or p["id"], p.get("summary") or ""
        v.meta, v.growth = meta, growth.get(p["id"]) or {"refreshed": 0, "unlinked": set(), "pending": set()}
        v.chats = [scan.by_key[k] for k in held.get(p["id"], []) if k in scan.by_key]
        v.title_terms = terms(v.title) - scan.generic
        v.meta_terms = {t for t in (meta["terms"] if meta else []) if not t.startswith("@")}
        recurring = Counter(t for c in v.chats for t in c.terms if not t.startswith("@"))
        v.terms = (v.title_terms | terms(v.summary) | v.meta_terms
                   | {t for t, k in recurring.items() if k >= 2}) - scan.generic
        v.roots = Counter()
        for c in v.chats:
            v.roots.update(c.roots)
        top = max(v.roots.values()) if v.roots else 0
        v.main_roots = {r for r, w in v.roots.items() if w >= max(2, 0.25 * top)}  # where its work mostly happens
        v.root_tokens = {root_token(r) for r in v.main_roots}
        v.declined = set()
        out.append(v)
    return out


def match(chat, view, df, n):
    """(score, strong, maybe) for one unlinked chat against one project. Strong: plainly the same work (the chat
    mostly worked in the project's main repo or vault and shares a topic word, or it carries two of the project's
    title words); it may be linked without asking the model. Maybe: worth showing the model in the project's next
    refresh."""
    words = {t for t in chat.terms if not t.startswith("@")}
    shared = words & view.terms
    title_hit = chat.title_terms & view.title_terms
    root_hit = set(chat.roots) & set(view.roots)
    top = chat.roots.most_common(1)[0][0] if chat.roots else None
    weight = sum(math.log((n + 1) / max(df.get(t, 1), 1)) for t in shared)
    score = weight + 2.0 * len(title_hit) + 3.0 * len(root_hit)
    strong = bool(top in view.main_roots and (shared or title_hit)) or len(title_hit) >= 2 \
        or (len(title_hit) == 1 and len(shared) >= 3)
    maybe = strong or bool(root_hit) or bool(title_hit) or (len(shared) >= 2 and weight >= 2 * math.log((n + 1) / 3))
    return score, strong, maybe


def plan_growth(views, chats, scan, dismissed_keys=()):
    """{project id: {"strong": [chat], "maybe": [chat]}} for unlinked chats that match one project clearly better
    than any other."""
    n = len(scan.recent)
    df = Counter(t for c in scan.recent for t in c.terms)
    plan = {}
    for c in chats:
        if c.key in dismissed_keys:
            continue
        scored = []
        for v in views:
            if c.key in (v.growth.get("unlinked") or set()) or c.key in v.declined:
                continue
            score, strong, maybe = match(c, v, df, n)
            if maybe:
                scored.append((score, strong, v))
        if not scored:
            continue
        scored.sort(key=lambda x: -x[0])
        best = scored[0]
        if len(scored) > 1 and scored[1][0] * 1.5 > best[0] and not (best[1] and not scored[1][1]):
            continue  # two projects fit about as well: let the person (or a later chat) decide
        slot = plan.setdefault(best[2].id, {"strong": [], "maybe": []})
        slot["strong" if best[1] else "maybe"].append(c)
    return plan


def _page(store, view):
    d = store.detail(view.id)
    have = store.file_named(view.id, CONTEXT_NAME)
    ctx = store.get_file(view.id, have[0])["content"] if have else ""
    return {"title": view.title, "summary": view.summary, "rules": d.get("rules") or "",
            "instructions": d.get("instructions") or "", "context": ctx}


def refresh(env, view, new_chats, known_chats, use_llm=True, dry_run=False, linked_now=0):
    """One project's refresh: one LLM call with its page as it stands and the chats he came back with. Links the
    chats the model confirms (`known_chats` are in it already), then applies the update (apply_draft keeps his
    edits). With no new or known chats (a first-pass backfill) it reads the project's own recent chats.
    `linked_now`: chats the caller linked just before (they count as new in the "Updated by Hermes" mark).
    Returns the apply result (with "declined": the offered chats the model left out), a would-grow entry on a dry
    run, or None when the model gave nothing usable (or there is nothing to read)."""
    m, store = env.manage(), env.store()
    known_chats = list(dict.fromkeys(known_chats))
    offered = [c for c in new_chats if c not in known_chats][:MAX_NEW_PER_REFRESH]
    if not known_chats and not offered:
        known_chats = sorted(view.chats, key=lambda c: -c.last)[:4]
        if not known_chats:
            return None
    candidates = known_chats + offered
    topic = view.terms | {t for c in candidates for t in c.title_terms}
    bodies = _bodies(env, candidates)
    files = gather_files(env, candidates + [c for c in view.chats[:4] if c not in candidates], bodies, topic)
    if dry_run and not use_llm:
        return {"project_id": view.id, "title": view.title, "chats": len(offered), "ours": view.ours,
                "files": _names(_auto_files(files, [], True)) if view.ours else []}
    page = _page(store, view)
    text = env.llm(_drafting_bot(candidates), SYSTEM,
                   build_prompt(candidates, bodies, files, [], explicit=False, current=page, known=len(known_chats)))
    draft = parse_draft(text, len(candidates), files)
    if draft is None:
        return None
    chosen = [candidates[i] for i in draft["chats"]]
    picked = known_chats + [c for c in chosen if c not in known_chats]
    declined = [c.key for c in offered if c not in picked]
    if not view.ours:
        draft = dict(draft, title=view.title)
    # A project he made himself only gets its chats: its files stay the ones he chose.
    auto = _auto_files(files, draft["files"], True, chats=picked + view.chats) if view.ours else []
    if dry_run:
        return {"project_id": view.id, "title": view.title, "chats": len([c for c in picked if c not in view.chats]),
                "files": _names(auto), "ours": view.ours, "rules": bool(draft["rules"])}
    with env.lock:
        live = store.chat_links()
        picked = [c for c in picked if live.get(c.key) in (None, view.id)]
        result = apply_draft(env, draft, picked + [c for c in view.chats if c not in picked],
                             view.meta["origin"] if view.ours else "chat",
                             set(view.meta["terms"]) if view.ours else set(), target=view.id, files=auto,
                             linked_now=linked_now)
        m.clear_pending(view.id)
    result["title"] = (_project_row(m, view.id) or {}).get("title") or view.title
    result["declined"] = declined
    return result


def _auto_files(candidates, picked, ours, chats=None):
    """The model's picks, plus a floor so a project never ends up with nothing: the newest files the chats wrote,
    the main repo's docs and the best vault note. With `chats`, only files from those chats (a chat the model left
    out brings none) and repo docs and vault notes."""
    if chats is not None:
        keys = {c.key for c in chats}
        candidates = [f for f in candidates if f[3] in ("repo", "vault") or f[2] in keys]
        picked = [f for f in picked if f in candidates]
    out = list(picked)
    floor = [f for f in candidates if f[3] == "wrote"][:3] + [f for f in candidates if f[3] == "repo"][:3] \
        + [f for f in candidates if f[3] == "vault"][:1 if ours else 0]
    for f in floor:
        if f not in out and len(out) < MAX_FILES:
            out.append(f)
    return out


def _stale(view, scan):
    """Linked chats he came back to since Hermes last touched this project."""
    since = max(float(view.growth.get("refreshed") or 0), float((view.meta or {}).get("updated") or 0))
    return [c for c in view.chats if c.last > since + 60]


# ---------- the triggers ----------
def from_chat(env, profile, sid, stage=lambda name: None, rules=""):
    """Make (or refresh) the project for one chat, because he asked. `rules`: rules he stated for it (the CLI's
    --rules), kept in the drafted rules."""
    if profile not in env.profiles():
        raise AutoError("This bot isn't set up for projects on the Mac. Add it to HERMES_MOBILE_WORKSPACE_BOTS.",
                        403, "not_eligible")
    since = env.now() - WINDOW_DAYS * 86400
    con = env.ro(profile)
    if con is None:
        raise AutoError("This bot has no saved chats.", 404, "not_found")
    roots = _roots(env)
    try:
        source = chat_for(con, profile, sid, since=0)
        if source is None:
            raise AutoError("That chat isn't on the Mac.", 404, "not_found")
        others = [c for c in list_chats(con, profile, since) if c.key != source.key]
        add_activity(env, con, [source] + others, roots)
    finally:
        con.close()
    stage("reading")
    m, store = env.manage(), env.store()
    links = store.chat_links()
    metas = {x["id"]: x for x in m.all_meta()}
    held = links.get(source.key)
    target = None
    if held is not None:
        if held in m.archived_projects():
            m.restore_project(held)
        if held not in metas:
            title = next((p["title"] for p in env.projects() if p["id"] == held), held)
            return {"project_id": held, "action": "exists", "title": title, "chats": 0, "files": 0,
                    "instructions": False, "rules": False, "context": False}
        target = held
        known = set(metas[held]["chats"])
        others = [c for c in others if c.key in known] + [c for c in others if c.key not in known and c.key not in links]
    else:
        others = [c for c in others if c.key not in links]
    for pid in [p for p in env.profiles() if p != profile and not is_money_bot(p)]:
        con = env.ro(pid)
        if con is None:
            continue
        try:
            mine = [c for c in list_chats(con, pid, since) if c.key not in links]
            add_activity(env, con, mine, roots)
            others += mine
        finally:
            con.close()
    candidates = [source] + related(source, others)
    bodies = _bodies(env, candidates)
    topic = source.terms | {t for c in candidates[1:] for t in c.title_terms}
    files = gather_files(env, candidates, bodies, topic)
    stage("drafting")
    projects = [p for p in all_projects(env, m) if p["id"] != target and not p.get("hermes")]
    text = env.llm(profile, SYSTEM, build_prompt(candidates, bodies, files, projects, explicit=True,
                                                 stated=merge_rules(rules) if rules else ""))
    draft = parse_draft(text, len(candidates), files, explicit=True)
    if draft is None:
        raise AutoError("Hermes couldn't draft this project right now. Try again in a minute.", 502, "draft_failed")
    if rules:
        draft["rules"] = clean(merge_rules(rules, draft["rules"]), RULES_MAX * 2, multiline=True,
                               max_bytes=bridge_workspaces.MAX_RULES_BYTES)
    stage("saving")
    picked = [candidates[i] for i in draft["chats"]]
    ids = {p["id"] for p in projects}
    existing = None
    if target is None:
        existing = draft["existing"] if draft["existing"] in ids else near_duplicate(draft["title"], projects)
    shared = source.terms & set().union(*(c.terms for c in picked[1:])) if len(picked) > 1 else set()
    topic_terms = set(sorted(shared or source.terms)[:12])
    with env.lock:
        result = apply_draft(env, draft, picked, "chat", topic_terms, target=target, existing=existing,
                             files=_auto_files(files, draft["files"], True, chats=picked))
        meta = m.meta(result["project_id"])
        if meta and meta["state"] == "spotted":
            m.keep_project(result["project_id"])  # he asked for it: no longer just a suggestion
    return result


def refresh_project(env, pid, stage=lambda name: None):
    """Grow one project now (`hm-project refresh <project>`): link the chats that match it and refresh its page."""
    m, store = env.manage(), env.store()
    stage("reading")
    scan = Scan(env, env.now())
    links = store.chat_links()
    views = {v.id: v for v in project_views(env, m, store, scan, links)}
    declined = _declined(m, env.now())
    for v in views.values():
        v.declined = _declined_for(declined, v.id)
    view = views.get(pid)
    if view is None:
        raise AutoError("No project of yours has that id (or it's one of Hermes's own, which follow their folder).",
                        404, "not_found")
    free = [c for c in scan.recent if c.key not in links and not _env_owned(env, c)]
    plan = plan_growth(list(views.values()), free, scan).get(pid) or {"strong": [], "maybe": []}
    fresh = plan["strong"] + plan["maybe"]
    known = _stale(view, scan)[:4] if view.ours else []
    if not fresh and not known and not view.chats:  # nothing to read: asking the model could never help
        raise AutoError("This project has no chats yet, so there is nothing to refresh. Open a chat in it, or run "
                        "hm-project create from a chat about it.", 409, "no_chats")
    stage("drafting")
    result = refresh(env, view, fresh, known)
    if result is None:
        raise AutoError("Hermes couldn't refresh this project right now. Try again in a minute.", 502, "draft_failed")
    declined = _declined(m, env.now())  # re-read: a pass may have run meanwhile
    for key in result.pop("declined", []):
        declined["\x1f".join((pid,) + tuple(key))] = env.now()
    m.detector_set("declined", declined)
    return result


def _env_owned(env, c):
    try:
        return bool(env.owned(c.profile, c.cwd))
    except Exception:  # noqa: BLE001
        return True


def quick_link(env, profile, sid):
    """The cheap check after a reply finishes: when this chat plainly belongs to an existing project (same repo or
    vault and a shared topic word, or the project's title words), link it now and leave the refresh to the next
    pass. No LLM call. Returns the project id, or None."""
    if profile not in env.profiles() or is_money_bot(profile):
        return None
    m, store = env.manage(), env.store()
    links = store.chat_links()
    con = env.ro(profile)
    if con is None:
        return None
    try:
        try:
            chat = chat_for(con, profile, sid, env.now() - WINDOW_DAYS * 86400)
        except AutoError:
            return None
        if chat is None or chat.key in links or not chat.days or _env_owned(env, chat):
            return None
    finally:
        con.close()
    if any(chat.key in d["chats"] for d in m.dismissed_topics()):
        return None
    scan = Scan(env, env.now())
    chat = scan.by_key.get(chat.key, None)
    if chat is None:
        return None
    views = project_views(env, m, store, scan, links)
    declined = _declined(m, env.now())
    for v in views:
        v.declined = _declined_for(declined, v.id)
    plan = plan_growth(views, [chat], scan)
    pid = next((p for p, slot in plan.items() if slot["strong"]), None)
    if pid is None:
        return None
    with env.lock:
        _, fresh = link_chats(env, store, pid, [chat])
        if not fresh:
            return None
        m.add_pending(pid, [chat.key])
        meta = m.meta(pid)
        if meta and meta["state"] != "dismissed":
            m.save_meta(pid, meta["origin"], meta["state"], meta["terms"], set(meta["chats"]) | {chat.key},
                        meta["written"], meta["days"])
        m.mark_grown(pid, {"chats": 1, "files": 0, "fields": []}, env.now())
    title = next((v.title for v in views if v.id == pid), pid)
    env.log("autoprojects: linked a chat to %s" % title)
    return pid


def _preview_title(cluster):
    """A dry run's name for a topic: its words, folder first."""
    words = sorted(cluster.terms, key=lambda t: (not t.startswith("@"), t))
    return " ".join(w.lstrip("@") for w in words[:4])


def _declined(m, now):
    """Chats a project's refresh call said don't belong to it, remembered for REJECT_TTL: {"pid\x1fbot\x1fsid": ts}."""
    raw = m.detector_get("declined", {}) or {}
    return {k: float(v) for k, v in raw.items() if isinstance(k, str) and now - float(v or 0) < REJECT_TTL}


def _declined_for(declined, pid):
    out = set()
    for k in declined:
        parts = k.split("\x1f")
        if len(parts) == 3 and parts[0] == pid:
            out.add((parts[1], parts[2]))
    return out


def detect(env, dry_run=False, force=False, use_llm=True):
    """The background pass: link and refresh the projects he came back to, then make new ones for topics he keeps
    returning to. Returns a report; `dry_run` writes nothing (no project, link, memory or run stamp) and asks the
    model only about new topics (and not at all without `use_llm`)."""
    m, store = env.manage(), env.store()
    now = env.now()
    last = m.detector_get("last_run", 0) or 0
    first = int(m.detector_get("version", 0) or 0) < VERSION
    if not force and not dry_run and not first and now - float(last) < RUN_EVERY:
        return {"skipped": "recent", "last_run": last}
    links = store.chat_links()
    dismissed = m.dismissed_topics()
    gone = set().union(*(d["chats"] for d in dismissed)) if dismissed else set()
    scan = Scan(env, now)
    chats = [c for c in scan.recent if c.key not in links and c.key not in gone and not _env_owned(env, c)]
    report = {"scanned": len(chats), "first": first, "candidates": [], "created": [], "would_create": [],
              "grown": [], "would_grow": [], "rejected": []}
    views = project_views(env, m, store, scan, links)
    declined = _declined(m, now)
    for v in views:
        v.declined = _declined_for(declined, v.id)
    by_id = {v.id: v for v in views}
    plan = plan_growth(views, chats, scan, gone)
    strong_keys = {c.key for slot in plan.values() for c in slot["strong"]}

    # Topics among the chats no project plainly holds. A topic an existing project already is grows that project;
    # a topic of its own keeps its chats (they are no project's "maybe" any more).
    rest = [c for c in chats if c.key not in strong_keys]
    projects = all_projects(env, m)
    gone_ids = m.archived_projects()
    archived = [p for p in m.managed_projects() if p["id"] in gone_ids]
    rejected = m.detector_get("rejected", {}) or {}
    topics = []
    for cl in clusters(rest, generic=scan.generic)[:12]:
        entry = {"terms": sorted(cl.terms), "chats": len(cl.chats), "days": cl.days}
        cover = covering_project(cl.terms, [p for p in projects if not p.get("hermes")], views)
        if dismissed_match(cl, dismissed):
            entry["skip"] = "dismissed"
        elif cover in by_id:
            entry["skip"] = "grows:%s" % cover
            slot = plan.setdefault(cover, {"strong": [], "maybe": []})
            slot["maybe"] += [c for c in cl.chats if c not in slot["maybe"] and c.key not in by_id[cover].declined]
        elif cover:
            entry["skip"] = "has_project"
        elif covering_project(cl.terms, archived):
            entry["skip"] = "archived"
        else:
            seen = rejected.get(cl.fp)
            if seen and now - float(seen.get("ts", 0)) < REJECT_TTL and len(cl.chats) <= int(seen.get("n", 0)) + 1:
                entry["skip"] = "rejected"
        report["candidates"].append(entry)
        if not entry.get("skip"):
            topics.append(cl)
    for cl in topics:
        for slot in plan.values():
            slot["maybe"] = [c for c in slot["maybe"] if c.key not in cl.keys]

    # Growth: one refresh call per project, most evidence first.
    refreshes = MAX_REFRESH + (2 if first else 0)
    order = []
    for v in views:
        slot = plan.get(v.id) or {"strong": [], "maybe": []}
        pending = [scan.by_key[k] for k in v.growth.get("pending") or set() if k in scan.by_key]
        stale = _stale(v, scan) if v.ours else []
        backfill = first and v.ours and not (store.detail(v.id).get("rules") or "")
        if slot["strong"] or slot["maybe"] or pending or stale or backfill:
            weight = 3 * len(slot["strong"]) + len(slot["maybe"]) + 2 * len(pending) + len(stale) + (1 if backfill else 0)
            order.append((weight, v, slot, pending, stale))
    for weight, v, slot, pending, stale in sorted(order, key=lambda x: (-x[0], x[1].id)):
        strong = [c for c in slot["strong"] if c.key not in links]
        known = list(dict.fromkeys(pending + stale))[:4]
        if dry_run:
            entry = refresh(env, v, strong + slot["maybe"], known, use_llm=False, dry_run=True)
            if entry is not None:  # None: nothing new, and none of its chats in the window to read
                report["would_grow"].append(dict(entry, chats=len(strong) + len(slot["maybe"]), strong=len(strong),
                                                 confirm="llm" if slot["maybe"] else ""))
            continue
        if strong:
            with env.lock:
                _, strong = link_chats(env, store, v.id, strong)
                if v.ours and strong:
                    meta = m.meta(v.id)
                    m.save_meta(v.id, meta["origin"], meta["state"], meta["terms"],
                                set(meta["chats"]) | {c.key for c in strong}, meta["written"], meta["days"])
                v.chats += [c for c in strong if c not in v.chats]
        if not (use_llm and refreshes > 0 and (v.ours or slot["maybe"])):
            if strong:
                m.mark_grown(v.id, {"chats": len(strong), "files": 0, "fields": []}, now)
                if v.ours:
                    m.add_pending(v.id, [c.key for c in strong])
                report["grown"].append({"project_id": v.id, "title": v.title, "chats": len(strong), "files": 0,
                                        "action": "linked"})
            continue
        refreshes -= 1
        result = refresh(env, v, strong + slot["maybe"], list(dict.fromkeys(known + strong)),
                         linked_now=len(strong) + len(pending))
        if result is None:
            if strong:
                m.mark_grown(v.id, {"chats": len(strong), "files": 0, "fields": []}, now)
            continue
        for key in result.pop("declined", []):
            declined["\x1f".join((v.id,) + tuple(key))] = now
        report["grown"].append(result)

    # New projects.
    calls, cap = MAX_LLM_CALLS + (2 if first else 0), MAX_CREATED_FIRST if first else MAX_CREATED
    for cl in topics:
        if len(report["created"]) + len(report["would_create"]) >= cap:
            break
        candidates = cl.chats[:8]
        if not use_llm:
            if dry_run:
                bodies = _bodies(env, candidates)
                files = gather_files(env, candidates, bodies, cl.terms)
                report["would_create"].append({"title": _preview_title(cl), "chats": len(cl.chats), "days": cl.days,
                                               "files": _names(_auto_files(files, [], True))})
            continue
        if calls <= 0:
            break
        calls -= 1
        bodies = _bodies(env, candidates)
        files = gather_files(env, candidates, bodies, cl.terms)
        text = env.llm(_drafting_bot(candidates), SYSTEM, build_prompt(candidates, bodies, files, projects, explicit=False))
        draft = parse_draft(text, len(candidates), files)
        if draft is None:
            report["rejected"].append({"terms": sorted(cl.terms), "reason": "no_draft"})
            continue
        picked = [candidates[i] for i in draft["chats"]]
        days = set().union(*(c.days for c in picked)) if picked else set()
        mine = [p for p in projects if not p.get("hermes")]
        existing = draft["existing"] if draft["existing"] in {p["id"] for p in mine} else near_duplicate(draft["title"], mine)
        if existing:
            # A near-duplicate of a project he has: these chats grow that one instead of making a second.
            target = by_id.get(existing)
            if dry_run or target is None:
                report["would_grow" if dry_run else "rejected"].append(
                    {"project_id": existing, "title": draft["title"], "chats": len(picked), "reason": "existing"})
                if not dry_run:
                    rejected[cl.fp] = {"ts": now, "n": len(cl.chats)}
                continue
            result = refresh(env, target, picked, [])
            if result is not None:
                result.pop("declined", None)
                report["grown"].append(result)
            continue
        if not (draft["is_project"] and len(picked) >= MIN_CHATS and len(days) >= MIN_DAYS):
            report["rejected"].append({"terms": sorted(cl.terms), "reason": "not_a_project"})
            if not dry_run:
                rejected[cl.fp] = {"ts": now, "n": len(cl.chats)}
            continue
        auto = _auto_files(files, draft["files"], True, chats=picked)
        if dry_run:
            report["would_create"].append({"title": draft["title"], "summary": draft["summary"], "chats": len(picked),
                                           "days": len(days), "files": _names(auto),
                                           "rules": len(draft["rules"].splitlines())})
            continue
        with env.lock:
            # Re-check under the lock: he may have linked one of these chats a moment ago.
            if any(c.key in store.chat_links() for c in picked):
                continue
            result = apply_draft(env, draft, picked, "spotted", cl.terms, files=auto)
        report["created"].append(result)
        projects = all_projects(env, m)
    if not dry_run:
        fresh = {fp: v for fp, v in rejected.items() if now - float(v.get("ts", 0)) < REJECT_TTL}
        m.detector_set("rejected", fresh)
        m.detector_set("declined", declined)
        m.detector_set("last_run", now)
        m.detector_set("version", VERSION)
    return report


def _names(files):
    """File names as a project would keep them (a second repo's README carries its repo's name)."""
    out, seen = [], set()
    for f in files:
        name = file_name(f[0])
        if name.lower() in seen and len(f) > 4 and f[4]:
            name = "%s-%s" % (file_name(f[4]), name)
        seen.add(name.lower())
        out.append(name)
    return out


# ---------- jobs: long calls, polled by the phone and the CLI ----------
class Jobs:
    STAGES = ("queued", "reading", "drafting", "saving", "done", "failed")

    def __init__(self, keep=32, ttl=3600):
        self._jobs, self._lock, self.keep, self.ttl = {}, threading.Lock(), keep, ttl

    def start(self, kind, work):
        """Run `work(stage)` on a thread; `stage(name)` moves the job along. Returns the job's first view."""
        jid = "apj_" + secrets.token_hex(12)
        job = {"id": jid, "kind": kind, "state": "queued", "result": None, "error": None, "code": None,
               "started": time.time(), "updated": time.time()}
        with self._lock:
            now = time.time()
            for k, v in list(self._jobs.items()):
                if now - v["updated"] > self.ttl:
                    del self._jobs[k]
            while len(self._jobs) >= self.keep:
                del self._jobs[min(self._jobs, key=lambda k: self._jobs[k]["updated"])]
            self._jobs[jid] = job

        def stage(name):
            with self._lock:
                job.update(state=name, updated=time.time())

        def run():
            try:
                result = work(stage)
                with self._lock:
                    job.update(state="done", result=result, updated=time.time())
            except AutoError as e:
                with self._lock:
                    job.update(state="failed", error=str(e), code=e.code, updated=time.time())
            except Exception as e:  # noqa: BLE001  (the type only: never a path or a transcript)
                with self._lock:
                    job.update(state="failed", error="Making the project failed (%s)." % type(e).__name__,
                               code="failed", updated=time.time())
        threading.Thread(target=run, name="autoproject-" + kind, daemon=True).start()
        return self.view(jid)

    def view(self, jid):
        with self._lock:
            job = self._jobs.get(jid)
            return dict(job) if job else None
