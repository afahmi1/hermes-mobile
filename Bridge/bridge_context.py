"""What is filling a chat's context window, by category, for the phone's chat sheet and the Status tab.

Measured versus estimated:

- The total in use is Hermes's own figure when it has one: the gateway's ``session.context_breakdown``
  (provider-reported prompt tokens of the latest call, plus Hermes's estimate of anything appended since),
  else the ``_usage_anchor`` Hermes saves on the session (the same provider reading, frozen), else an estimate.
- The window is the gateway's ``context_max``, else Hermes's own context-length and models.dev caches.
- The split is an estimate: Hermes's category estimates for the fixed parts (instructions, tools, skills,
  memory) and this module's own split of the live conversation (the rows Hermes replays to the model: a
  compacted chat's summary plus what came after it). Sizes use Hermes's rough rule (UTF-8 bytes / 4, a flat
  price per image), then every category is scaled so they add up to the measured total.

Nothing here writes to Hermes except ``compact``, which asks the gateway to compress the chat the same way
``/compress`` does (a fenced ``session.mutate``), and refuses while a reply is running. Reads run on a small
worker pool and are cached; a request gets the cached reading or 202 at once and never waits on the gateway.
The response carries short labels and sizes only, never the chat's text.
"""
from __future__ import annotations

import concurrent.futures
import json
import re
import sqlite3
import threading
import time
from contextlib import closing
from pathlib import Path

FEATURE = "context_breakdown_v1"

# Display order: the fixed overhead every request carries, then the conversation.
CATEGORIES = (
    ("instructions", "Instructions"),
    ("tools", "Tool definitions"),
    ("skills", "Skills list"),
    ("memory", "Memory"),
    ("summary", "Earlier summary"),
    ("user", "Your messages"),
    ("replies", "Replies"),
    ("thinking", "Thinking"),
    ("tool_results", "Tool results"),
    ("attachments", "Attachments"),
)
LABELS = dict(CATEGORIES)
# Hermes's gateway categories folded into the phone's.
_GATEWAY = {"system_prompt": "instructions", "rules": "instructions", "tool_definitions": "tools", "mcp": "tools",
            "subagent_definitions": "tools", "skills": "skills", "memory": "memory"}

CHARS_PER_TOKEN = 4
IMAGE_TOKENS = 1500  # Hermes's flat per-image price before it learns the provider's (agent.image_token_cost)
MAX_ROWS = 20000  # bounded work: a context window never holds more live rows than this
TOP_ITEMS = 5
FRESH_SECONDS = 20  # a reading this young is served as is
KEEP_SECONDS = 15 * 60  # an older one is still served (marked stale) while a new one is computed
GATEWAY_SECONDS = 25

_SKILLS_BLOCK = re.compile(r"<available_skills>.*?</available_skills>", re.S)
_CJK_DENSE = re.compile("[\u1100-\u11ff\u2e80-\u9fff\ua960-\ua97f\uac00-\ud7af\uf900-\ufaff\uff00-\uffef]")
_SUMMARY_HEAD = re.compile(r"^\s*\[CONTEXT (?:COMPACTION|SUMMARY)")
_PHONE_NOTE = re.compile(r"\[Prometheus phone\][^\n]*(?:\n(?!\n)[^\n]*)*")
# The bridge's own attachment notes (bridge_turns._media_notes and _document_note), and inline image data.
_ATTACHMENT_NOTES = (
    re.compile(r"(?s)\[The user sent a text document: '[^'\n]*'\. Its content has been included below\.[^\n]*\]\n"
               r"\[Content of [^\]\n]*\]:\n.*?(?=\n\n\[The user sent |\nThe user (?:attached|sent) |\Z)"),
    re.compile(r"\[The user sent (?:a text document|a video|an image file|a document|an image)[^\n]*\]?"),
    re.compile(r"(?m)^[ \t]*The user (?:attached|sent) (?:an image|a photo|a file|a video clip|an audio file)\b[^\n]*$"),
    re.compile(r'\{"type":\s*"image_url",\s*"image_url":\s*\{"url":\s*"data:[^"]*"\s*(?:,[^{}]*)?\}\s*\}'),
    re.compile(r"(?s)\[(?:Video|Audio|Media) digest[^\n]*\].*?(?=\n\n\[|\Z)"),
)
_IMAGE_PARTS = {"image_url", "input_image", "image"}
_TEXT_PARTS = {"text", "input_text", "output_text"}
# Plain names for the tools that fill most chats; anything else reads as its own name.
# What a big tool result is, when "<tool> output" would say less.
_RESULT_LABELS = {"read_file": "file contents", "skill_view": "skill loaded", "web_extract": "web page",
                  "delegate_task": "subagent report", "session_search": "chat search results",
                  "web_search": "web search results", "search_files": "file search results"}
_TOOL_NOUNS = {
    "terminal": "terminal", "read_file": "file read", "write_file": "file write", "patch": "file edit",
    "search_files": "file search", "execute_code": "code run", "skill_view": "skill", "skill_manage": "skill edit",
    "web_search": "web search", "web_extract": "web page", "vision_analyze": "image check", "delegate_task": "subagent",
    "session_search": "chat search", "tool_describe": "tool lookup", "tool_search": "tool lookup", "memory": "memory",
    "computer_use": "screen", "process": "process", "process_manage": "process", "todo": "to-do list",
    "image_generate": "image", "clarify": "question", "browser_exec": "browser", "browser_cdp": "browser",
}


# ── sizing ───────────────────────────────────────────────────────────────────

def tokens(text) -> int:
    """Hermes's ``estimate_tokens_rough``: CJK ~1 token a character, everything else UTF-8 bytes / 4."""
    if not text:
        return 0
    text = text if isinstance(text, str) else json.dumps(text, ensure_ascii=False)
    if text.isascii():
        return (len(text) + 3) // CHARS_PER_TOKEN
    rest = _CJK_DENSE.sub("", text)
    return len(text) - len(rest) + (len(rest.encode("utf-8", "replace")) + 3) // CHARS_PER_TOKEN


def _image_cost() -> int:
    try:
        from agent.image_token_cost import current_image_token_cost
        return int(current_image_token_cost()) or IMAGE_TOKENS
    except Exception:
        return IMAGE_TOKENS


def _parts(content):
    """(text the model reads, images) for a message content: a string, a list of parts or a JSON string of one."""
    if isinstance(content, str):
        stripped = content.lstrip()
        if stripped[:1] in "[{" and '"type"' in stripped[:200]:
            try:
                content = json.loads(content)
            except ValueError:
                return content, 0
        else:
            return content, 0
    if isinstance(content, dict):
        content = content.get("content") if content.get("_multimodal") else [content]
    if not isinstance(content, list):
        return "", 0
    text, images = [], 0
    for part in content:
        if isinstance(part, str):
            text.append(part)
        elif isinstance(part, dict):
            kind = part.get("type")
            if kind in _IMAGE_PARTS:
                images += 1
            elif kind in _TEXT_PARTS or "text" in part:
                text.append(str(part.get("text") or ""))
    return "\n".join(text), images


def _tool_noun(name) -> str:
    name = str(name or "").strip()
    if not name:
        return "tool"
    if name in _TOOL_NOUNS:
        return _TOOL_NOUNS[name]
    if name.startswith("browser"):
        return "browser"
    if name.startswith("mcp_"):
        # mcp__<server>__<tool> (server may hold underscores) or mcp_<server>_<tool> (first word is the server).
        server = name.split("__")[1] if "__" in name else name.split("_")[1] if name.count("_") > 1 else ""
        return (server.replace("_", " ").strip() or "connector") + " tool"
    return name.replace("_", " ")[:32]


def _thinking_text(msg) -> str:
    """The reasoning a request carries: ``reasoning_content`` when set (Hermes promotes ``reasoning`` into it,
    never sends both), else ``reasoning``. Encrypted provider items are not text and are not priced here."""
    for key in ("reasoning_content", "reasoning"):
        value = msg.get(key)
        if isinstance(value, str) and value.strip():
            return value
    details = msg.get("reasoning_details")
    if isinstance(details, list):
        return "\n".join(str(d.get("text") or d.get("summary") or "") for d in details if isinstance(d, dict))
    return ""


def _strip(text, pattern, into):
    """Move every match of ``pattern`` out of ``text`` into the ``into`` list; return what is left."""
    found = pattern.findall(text) if pattern.groups == 0 else [m.group(0) for m in pattern.finditer(text)]
    if not found:
        return text
    into.extend(found)
    return pattern.sub("", text)


def split_conversation(messages, image_cost=IMAGE_TOKENS):
    """Estimated tokens per conversation category, the biggest single items, and how many summaries it holds.

    ``messages`` is the live model history (OpenAI-shaped dicts as Hermes replays them). Thinking counts only
    for the newest turn: earlier turns' reasoning does not ride the wire (Hermes's own estimate rule)."""
    totals = {key: 0 for key, _ in CATEGORIES}
    items = []
    names = {}
    summaries = 0
    last_user = max((i for i, m in enumerate(messages) if isinstance(m, dict) and m.get("role") == "user"), default=-1)

    def add(category, amount, label):
        if amount > 0:
            totals[category] += amount
            items.append((amount, label, category))

    for index, msg in enumerate(messages):
        if not isinstance(msg, dict):
            continue
        role = msg.get("role")
        api = msg.get("api_content")
        content = api if isinstance(api, str) and api and role in ("user", "assistant") else msg.get("content")
        text, images = _parts(content)
        if msg.get("_compressed_summary") or (role in ("user", "assistant") and _SUMMARY_HEAD.match(text or "")):
            summaries += 1
            add("summary", tokens(text), "earlier summary")
            continue
        if images:
            totals["attachments"] += images * image_cost
            for _ in range(images):
                items.append((image_cost, "image", "attachments"))
        if role == "user":
            notes, instructions = [], []
            text = _strip(text, _PHONE_NOTE, instructions)
            for pattern in _ATTACHMENT_NOTES:
                text = _strip(text, pattern, notes)
            totals["instructions"] += sum(tokens(n) for n in instructions)
            for note in notes:
                add("attachments", tokens(note), "attached document" if "[Content of" in note else "attachment note")
            kind = msg.get("display_kind") or ""
            if kind in ("process_complete", "async_delegation_complete", "internal_notification"):
                add("tool_results", tokens(text), "background result")
            else:
                add("user", tokens(text), "pasted text" if text.lstrip().startswith("[Pasted") else "your message")
        elif role == "assistant":
            add("replies", tokens(text), "reply")
            if index > last_user:
                add("thinking", tokens(_thinking_text(msg)), "thinking")
            for call in msg.get("tool_calls") or []:
                fn = call.get("function") if isinstance(call, dict) else None
                if not isinstance(fn, dict):
                    continue
                noun = _tool_noun(fn.get("name"))
                for key in (call.get("id"), call.get("call_id")):
                    if key:
                        names[key] = fn.get("name")
                add("tool_results", tokens(fn.get("arguments")) + tokens(fn.get("name")), noun + " call")
        elif role == "tool":
            name = msg.get("tool_name") or msg.get("name") or names.get(msg.get("tool_call_id"))
            add("tool_results", tokens(text), _RESULT_LABELS.get(name) or _tool_noun(name) + " output")
        elif role == "system":
            totals["instructions"] += tokens(text)
    items.sort(key=lambda item: -item[0])
    return totals, items[:TOP_ITEMS], summaries


def stored_fixed(system_prompt, tool_defs=None):
    """The fixed categories from a session's frozen system prompt and tool pin (no live agent)."""
    out = {}
    if system_prompt:
        skills = _SKILLS_BLOCK.search(system_prompt)
        out["skills"] = tokens(skills.group(0)) if skills else 0
        out["instructions"] = tokens(system_prompt.replace(skills.group(0), "") if skills else system_prompt)
    if tool_defs:
        out["tools"] = tokens(tool_defs)
    return out


def gateway_fixed(payload):
    """Hermes's gateway categories (``agent.context_breakdown``) folded into the phone's fixed categories."""
    out = {}
    for cat in (payload or {}).get("categories") or []:
        key = _GATEWAY.get(str(cat.get("id") or ""))
        if key and isinstance(cat.get("tokens"), int):
            out[key] = out.get(key, 0) + max(0, cat["tokens"])
    return out


def anchored_total(model_config, messages):
    """Hermes's saved provider reading (``model_config._usage_anchor``) plus an estimate of rows since it.
    None when there is no anchor or the transcript was cut below it (a compaction or undo since)."""
    anchor = (model_config or {}).get("_usage_anchor") if isinstance(model_config, dict) else None
    if not isinstance(anchor, dict):
        return None
    prompt, base = anchor.get("prompt_tokens"), anchor.get("base_count")
    if not isinstance(prompt, int) or prompt <= 0 or not isinstance(base, int) or not 0 < base <= len(messages):
        return None
    delta = messages[base:]
    if delta and isinstance(delta[0], dict) and delta[0].get("role") == "assistant":
        delta = delta[1:]  # the response that reading came with is already inside the next prompt's count
    extra = sum(split_conversation(delta, _image_cost())[0].values()) if delta else 0
    return prompt + extra, "provider_usage_plus_estimate" if extra else "provider_usage"


def build(fixed, conversation, items, summaries, used=None, window=None, source="estimate", model=None,
          message_count=0):
    """The phone's payload: categories scaled so they add up to the measured total."""
    raw = {key: 0 for key, _ in CATEGORIES}
    for part in (fixed, conversation):
        for key, value in (part or {}).items():
            if key in raw and isinstance(value, (int, float)) and value > 0:
                raw[key] += value
    estimated = sum(raw.values())
    measured = isinstance(used, int) and used > 0 and source != "estimate"
    total = used if measured else estimated
    if window and total > window:
        total = window  # one prompt can't exceed the window; the excess is estimate drift
    scale = total / estimated if estimated else 0.0
    cats = [{"id": key, "label": label, "tokens": round(raw[key] * scale)} for key, label in CATEGORIES
            if round(raw[key] * scale) > 0]
    drift = total - sum(c["tokens"] for c in cats)
    if cats and drift:
        max(cats, key=lambda c: c["tokens"])["tokens"] += drift  # rounding: the parts add up exactly
    biggest = [{"label": label, "category": category, "tokens": round(amount * scale)}
               for amount, label, category in items if round(amount * scale) > 0]
    return {
        "used": total, "window": window or None,
        "percent": min(100, round(total * 100 / window)) if window and total else (0 if window else None),
        "measured": measured, "source": source if measured else "estimate", "split_estimated": True,
        "categories": cats, "biggest": biggest, "summaries": summaries, "messages": message_count,
        "model": model or None,
    }


# ── reading Hermes ───────────────────────────────────────────────────────────

def _decode(value):
    if isinstance(value, str) and value[:1] in "[{":
        try:
            return json.loads(value)
        except ValueError:
            return value
    return value


def sqlite_history(db_path, session_id):
    """Plain SQLite fallback for installs without Hermes's storage interface: follow compression continuations
    to the newest, then its live rows (``active = 1``), in order. Returns (tip id, messages, session facts)."""
    uri = Path(db_path).resolve().as_uri() + "?mode=ro"
    with closing(sqlite3.connect(uri, uri=True, timeout=5)) as db:
        db.row_factory = sqlite3.Row
        db.execute("BEGIN")  # Read the compression tip and its rows from the same snapshot.
        cols = {r[1] for r in db.execute("PRAGMA table_info(sessions)")}
        tip, seen = session_id, set()
        while tip not in seen:
            seen.add(tip)
            row = db.execute("SELECT id FROM sessions WHERE parent_session_id = ? AND id != ? ORDER BY started_at DESC "
                             "LIMIT 1", (tip, tip)).fetchone() if "parent_session_id" in cols else None
            if row is None or "end_reason" not in cols:
                break
            parent = db.execute("SELECT end_reason FROM sessions WHERE id = ?", (tip,)).fetchone()
            if parent is None or parent["end_reason"] != "compression":
                break
            tip = row["id"]
        record = db.execute("SELECT * FROM sessions WHERE id = ?", (tip,)).fetchone()
        if record is None:
            return None
        mcols = {r[1] for r in db.execute("PRAGMA table_info(messages)")}
        wanted = [c for c in ("role", "content", "tool_calls", "tool_name", "tool_call_id", "reasoning",
                              "reasoning_content", "reasoning_details", "api_content", "display_kind",
                              "_compressed_summary") if c in mcols]
        live = "AND active = 1" if "active" in mcols else ""
        rows = db.execute("SELECT %s FROM (SELECT * FROM messages WHERE session_id = ? %s ORDER BY id DESC LIMIT ?) "
                          "ORDER BY id" % (", ".join(wanted), live), (tip, MAX_ROWS + 1)).fetchall()
        prompt = record["system_prompt"] if "system_prompt" in record.keys() else None
        if not prompt and "system_prompt_hash" in record.keys() and record["system_prompt_hash"]:
            try:
                hit = db.execute("SELECT prompt FROM system_prompts WHERE hash = ?", (record["system_prompt_hash"],)).fetchone()
                prompt = hit[0] if hit else None
            except sqlite3.Error:
                prompt = None
    messages = []
    for r in rows[-MAX_ROWS:]:
        msg = {k: r[k] for k in wanted if r[k] not in (None, "")}
        for key in ("tool_calls", "reasoning_details"):
            if key in msg:
                msg[key] = _decode(msg[key])
        messages.append(msg)
    facts = {"model": record["model"], "model_config": _decode(record["model_config"]) if "model_config" in record.keys() else None,
             "system_prompt": prompt, "tool_defs": None, "truncated": len(rows) > MAX_ROWS}
    return tip, messages, facts


def hermes_history(db_path, session_id):
    """Through Hermes's storage interface, exactly what the gateway replays: the compression tip's active rows
    (``read_conversation``), minus Hermes's own bookkeeping rows. None when the interface is missing."""
    try:
        from persistence_assembly import open_persistence_reader
        from persistence.conversation.messages import ConversationRequest
    except ImportError:
        return None
    with open_persistence_reader(Path(db_path)) as store:
        if store.sessions.get(session_id) is None:
            return False
        try:
            tip = str(store.lineage.tip(session_id) or session_id)
        except Exception:
            tip = str(store.lineage.resolve_resume_target(session_id) or session_id)
        # The native API materializes the entire transcript before returning its first row.
        limit = getattr(store.messages, "assert_resume_safe", None)
        if limit is None:
            return None
        try:
            limit(tip, max_messages=MAX_ROWS, tip_only=True)
        except ValueError:
            return None
        messages = []
        for message in store.messages.read_conversation(tip, ConversationRequest(repair_alternation=True)):
            if message.role != "session_meta":
                messages.append(message.as_openai_message())
            if len(messages) >= MAX_ROWS:
                break
        record = store.sessions.get(tip)
    return tip, messages, {"model": getattr(record, "model", None), "model_config": getattr(record, "model_config", None),
                           "system_prompt": getattr(record, "system_prompt", None),
                           "tool_defs": pinned_defs(getattr(record, "tool_pin", None))}


def pinned_defs(pin):
    """The tool definitions a session pinned (``{"tools": [...], "version"}``), as saved. A legacy pin of bare
    names can't be sized without loading Hermes's tool registry (and its plugins) into this process: None."""
    tools = pin.get("tools") if isinstance(pin, dict) else pin
    defs = [t for t in tools if isinstance(t, dict)] if isinstance(tools, list) else []
    return defs or None


def window_for(home, model, model_config):
    """The model's window from Hermes's own caches (no network): context_length_cache.yaml, then models.dev."""
    if not model:
        return None
    config = model_config if isinstance(model_config, dict) else {}
    runtime = config.get("gateway_runtime") if isinstance(config.get("gateway_runtime"), dict) else {}
    base = (runtime.get("base_url") or config.get("base_url") or "").rstrip("/")
    provider = runtime.get("provider") or config.get("provider") or ""
    roots = [Path(home)] + ([Path(home).parent.parent] if Path(home).parent.name == "profiles" else [])
    for root in roots:
        try:
            text = (root / "context_length_cache.yaml").read_text(encoding="utf-8")
        except OSError:
            continue
        for key in ("%s@%s" % (model, base), "%s@%s/" % (model, base)):
            hit = re.search(r"^\s+%s:\s*(\d+)\s*$" % re.escape(key), text, re.M)
            if base and hit:
                return int(hit.group(1))
    bare = re.sub(r"\[[^\]]*\]$", "", model)
    for root in roots:
        try:
            catalog = json.loads((root / "models_dev_cache.json").read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        for slug in [provider] + [s for s in catalog if s != provider]:
            models = (catalog.get(slug) or {}).get("models") or {}
            entry = models.get(model) or models.get(bare) or models.get(bare.rsplit("/", 1)[-1])
            limit = (entry or {}).get("limit") or {}
            if isinstance(limit.get("context"), int) and limit["context"] > 0:
                if model.endswith("[1m]") and limit["context"] < 1_000_000:
                    return 1_000_000
                return limit["context"]
    return 1_000_000 if model.endswith("[1m]") else None


def gateway_breakdown(home, session_id):
    """Hermes's ``session.context_breakdown`` for the chat, or None (older Hermes, gateway down, not resumable)."""
    try:
        import bridge_turns as turns
    except ImportError:
        return None

    async def read():
        async with turns.connect(home) as client:
            snapshot = await turns._resume(client, session_id)
            canonical = snapshot.get("session_id") or session_id
            payload = await client.rpc("session.context_breakdown", session_id=canonical)
            payload = dict(payload or {})
            payload["_running"] = bool(snapshot.get("running"))
            return payload
    try:
        return turns.run(read(), timeout=GATEWAY_SECONDS, cancel=True)
    except Exception:
        return None


def compute(home, session_id, use_gateway=True):
    """One full reading. Read-only; call it off the request thread."""
    home = Path(home)
    db_path = home / "state.db"
    if not db_path.is_file():
        return None
    loaded = hermes_history(db_path, session_id)
    if loaded is None:
        loaded = sqlite_history(db_path, session_id)
    if not loaded:
        return None
    tip, messages, facts = loaded
    conversation, items, summaries = split_conversation(messages, _image_cost())
    live = gateway_breakdown(home, session_id) if use_gateway and not facts.get("truncated") else None
    used, source, window = None, "estimate", None
    fixed = gateway_fixed(live) if live else {}
    if live and isinstance(live.get("context_used"), int) and live["context_used"] > 0:
        used, source = live["context_used"], str(live.get("context_source") or "provider_usage")
        if source == "local_estimate":
            used, source = None, "estimate"
    if live and isinstance(live.get("context_max"), int) and live["context_max"] > 0:
        window = live["context_max"]
    if not fixed:
        fixed = stored_fixed(facts.get("system_prompt"), facts.get("tool_defs"))
    if used is None and not facts.get("truncated"):
        anchored = anchored_total(facts.get("model_config"), messages)
        if anchored:
            used, source = anchored
    model = (live or {}).get("model") or facts.get("model")
    if not window:
        window = window_for(home, model, facts.get("model_config"))
    payload = build(fixed, conversation, items, summaries, used=used, window=window, source=source,
                    model=model, message_count=len(messages))
    payload["session_id"] = tip
    payload["running"] = bool((live or {}).get("_running"))
    return payload


# ── cache and workers ────────────────────────────────────────────────────────

_POOL = concurrent.futures.ThreadPoolExecutor(max_workers=2, thread_name_prefix="context")
_LOCK = threading.Lock()
_CACHE = {}  # (profile, session) -> (monotonic time, payload)
_FLIGHTS = {}  # (profile, session) -> future
_INVALIDATED = set()  # Active reads overtaken by a mutation.
_COMPACTIONS = {}  # (profile, session) -> {"state", "message", "at"}
_compute = compute  # tests swap this
MAX_FLIGHTS = 32
FAILED_READ_SECONDS = 3


def _run(key, home, sid):
    try:
        payload = _compute(home, sid)
        if payload is None:
            payload = 404
    except Exception:
        payload = 503
    with _LOCK:
        _FLIGHTS.pop(key, None)
        if key in _INVALIDATED:
            _INVALIDATED.remove(key)
            return None
        now = time.monotonic()
        cached = _CACHE.get(key)
        # A temporary read failure should not erase a still usable reading.
        if payload != 503 or not cached or now - cached[0] > KEEP_SECONDS or isinstance(cached[1], int):
            _CACHE[key] = (now, payload)
            if len(_CACHE) > 200:
                for old in sorted(_CACHE, key=lambda k: _CACHE[k][0])[:50]:
                    _CACHE.pop(old, None)
    return payload


def _can_compact():
    """Compacting goes through the gateway connection, which needs Hermes's venv (bridge_turns)."""
    global _COMPACT_OK
    if _COMPACT_OK is None:
        try:
            import bridge_turns  # noqa: F401
            _COMPACT_OK = True
        except ImportError:
            _COMPACT_OK = False
    return _COMPACT_OK


_COMPACT_OK = None


def _decorate(key, payload, age):
    out = dict(payload)
    out["age"] = round(age)
    out["stale"] = age > FRESH_SECONDS
    out["can_compact"] = _can_compact()
    compaction = _COMPACTIONS.get(key)
    if compaction and (compaction["state"] == "running" or time.time() - compaction["at"] < OUTCOME_SECONDS):
        out["compaction"] = dict(compaction)
    return out


def _read_error(status):
    if status == 404:
        return 404, {"error": "This chat has no context to show yet."}
    return 503, {"error": "Couldn't read this chat's context right now. Try again in a moment."}


def breakdown(profile, home, session_id, wait=0.0, refresh=False):
    """(status, body), without blocking: a fresh cached reading; else the computation starts on the worker pool
    and the answer is the older reading (marked stale) or 202 ``pending``. ``wait`` (tests) waits that long first."""
    key = (profile, session_id)
    now = time.monotonic()
    with _LOCK:
        cached = _CACHE.get(key)
        if cached and isinstance(cached[1], int):
            if not refresh and now - cached[0] <= FAILED_READ_SECONDS:
                return _read_error(cached[1])
            cached = None
        if cached and not refresh and now - cached[0] <= FRESH_SECONDS:
            return 200, _decorate(key, cached[1], now - cached[0])
        future = _FLIGHTS.get(key)
        if future is None and len(_FLIGHTS) < MAX_FLIGHTS:
            future = _POOL.submit(_run, key, home, session_id)
            _FLIGHTS[key] = future
    payload = None
    if wait > 0 and future is not None:
        try:
            payload = future.result(timeout=wait)
        except concurrent.futures.TimeoutError:
            pass
    if isinstance(payload, dict):
        return 200, _decorate(key, payload, 0)
    if cached and now - cached[0] <= KEEP_SECONDS:
        return 200, _decorate(key, cached[1], now - cached[0])
    if isinstance(payload, int):
        return _read_error(payload)
    if future is None:
        return _read_error(503)
    return 202, {"pending": True}


def invalidate(profile, session_id):
    with _LOCK:
        _invalidate((profile, session_id))


def _invalidate(key):
    _CACHE.pop(key, None)
    if key in _FLIGHTS:
        _INVALIDATED.add(key)


# ── compaction ───────────────────────────────────────────────────────────────

COMPACT_SECONDS = 300
OUTCOME_SECONDS = 600  # how long a finished compaction's outcome stays on the reading


def _summary_line(result):
    summary = (result or {}).get("summary")
    if isinstance(summary, dict):
        for key in ("headline", "message", "text"):
            if isinstance(summary.get(key), str) and summary[key].strip():
                return summary[key].strip()[:200]
        lines = summary.get("lines")
        if isinstance(lines, list) and lines:
            return str(lines[0]).strip()[:200]
    return None


def gateway_compact(home, session_id):
    """Ask Hermes to compress the chat (``session.mutate`` operation ``compress``, fenced on the chat's
    revision, like ``/compress``). Refuses while a reply is running. Returns (state, message)."""
    import bridge_turns as turns

    async def go():
        async with turns.connect(home) as client:
            for attempt in (1, 2):
                snapshot = await turns._resume(client, session_id)
                if snapshot.get("running"):
                    return "refused", "Hermes is replying in this chat. Compact it when the reply finishes."
                canonical = snapshot.get("session_id") or session_id
                try:
                    import uuid
                    result = await turns._rpc(
                        client, "session.mutate", session_id=canonical, operation="compress", payload={},
                        request_id=uuid.uuid4().hex, expected_revision=snapshot["revision"],
                        expected_generation=snapshot["execution_generation"]) or {}
                except turns.TurnError as exc:
                    if exc.code == 409 and attempt == 1 and "revision_conflict" in str(exc):
                        continue
                    return "failed", str(exc)
                if result.get("status") == "noop":
                    return "noop", _summary_line(result) or "Nothing to compact yet: the chat is short enough."
                return "done", _summary_line(result) or "Hermes summarized the earlier part of this chat."
            return "failed", "This chat changed on your Mac a moment ago. Try again."
    return turns.run(go(), timeout=COMPACT_SECONDS)


_gateway_compact = gateway_compact  # tests swap this


def compact(profile, home, session_id):
    """(status, body). Starts a compaction in the background; the breakdown reports its progress."""
    key = (profile, session_id)
    with _LOCK:
        current = _COMPACTIONS.get(key)
        if current and current.get("state") == "running":
            return 202, {"compaction": dict(current)}
        state = {"state": "running", "message": "Compacting. This takes a minute or two.", "at": time.time()}
        _COMPACTIONS[key] = state

    def work():
        try:
            outcome, message = _gateway_compact(home, session_id)
        except concurrent.futures.TimeoutError:
            outcome, message = "failed", "Compacting is taking longer than expected. Check the chat in a few minutes."
        except Exception as exc:
            outcome, message = "failed", "Couldn't compact this chat: %s" % (str(exc)[:200] or type(exc).__name__)
        with _LOCK:
            _COMPACTIONS[key] = {"state": outcome, "message": message, "at": time.time()}
            _invalidate(key)

    threading.Thread(target=work, name="context-compact", daemon=True).start()
    return 202, {"compaction": dict(state)}
