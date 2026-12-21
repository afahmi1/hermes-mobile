"""What the fast voice lane's lean model is told: a spoken-style system prompt and the chat's recent exchanges.

The history is read-only. It is seeded from the chat's transcript the way the bridge already reads one for the
phone (hermes_mobile_bridge.native_timeline_page: open_session_db, resume_target, get_messages), through READER,
which the bridge sets. Nothing here ever opens Hermes's state.db for writing.
"""
import threading
import time
from collections import OrderedDict, namedtuple

Chat = namedtuple("Chat", "profile home sid")
Exchange = namedtuple("Exchange", "user reply tools")

MAX_EXCHANGES = 8
MAX_TOKENS = 3000         # history budget, estimated at four characters a token
MAX_MESSAGE_CHARS = 1200  # one message's share; longer text keeps its start (answers lead)
RESEED_SECONDS = 120.0    # after a pause, read the transcript again: the desktop or iMessage may have added turns
MAX_CHATS = 64
READ_ROWS = 200           # newest transcript rows read on a seed; tool-heavy turns take many rows

# The spoken-style rules are Hermes's own, from the note it adds to every spoken turn:
# hermes-agent agent/voice_turn_route.py, VOICE_TURN_NOTE (lines 77-85 at 364f6582). The bridge adds no filler
# (docs/voice/bridge.md, "No acknowledgement") and its speech cutoff points the rest to the chat.
SPOKEN_RULES = (
    "- Talk the way you would in conversation: one to three short sentences unless they ask for detail.\n"
    "- No markdown, lists, tables, code blocks, headings or emoji.\n"
    "- Say each number once, with one unit system, naturally, the way a person says it.\n"
    "- Never read out URLs or file paths.\n"
    "- Start with the answer. Do not announce what you are about to do, and never use filler such as "
    "\"let me think\" or \"one moment\".\n"
    "- When the full answer would be long, give the gist in a few sentences and say the details are in the chat.\n"
)
HANDOFF_RULE = (
    "When to hand off: if a good answer needs anything you cannot do from this conversation and general knowledge "
    "(files, code, running or checking anything, tools, current or live data such as news, weather, prices, scores, "
    "today's date or time, their calendar, email or messages, looking something up, sending, saving or changing "
    "anything, or anything you would have to check), reply with exactly {sentinel} and nothing else. The full "
    "assistant then takes over at once with their words. Never pretend: do not say you checked, looked, sent, saved, "
    "updated or did anything, and never promise to do it later. If you are unsure whether you can answer well "
    "without checking, hand off."
)


def system_prompt(sentinel):
    return (
        "You are the user's assistant in this chat, answering out loud. They are talking to you by voice through "
        "their phone, and your reply is read aloud as you write it, so it must sound natural when heard.\n\n"
        "How to talk:\n" + SPOKEN_RULES + "\n"
        "What you can do: you have no tools, no files, no internet and nothing beyond this conversation. You can "
        "talk things through, explain, give opinions and advice, recall what was said earlier in this conversation, "
        "and answer from general knowledge that does not change from day to day.\n\n"
        + HANDOFF_RULE.format(sentinel=sentinel) + "\n\n"
        "The conversation so far follows; their newest words are last. A line in brackets such as [did: web_search] "
        "means the full assistant used those tools in that reply."
    )


def tokens(text):
    return len(text) // 4 + 4


def content_text(body):
    if isinstance(body, list):
        body = "\n".join(p["text"] for p in body if isinstance(p, dict) and isinstance(p.get("text"), str))
    return body.strip() if isinstance(body, str) else ""


def _tool_names(row):
    names = []
    for call in row.get("tool_calls") or []:
        fn = call.get("function") if isinstance(call, dict) else None
        if isinstance(fn, dict) and isinstance(fn.get("name"), str) and fn["name"]:
            names.append(fn["name"])
    return names


def parse_rows(rows):
    """Transcript rows (oldest first) to exchanges: user words, the final assistant text, tool names used between."""
    out = []
    for row in rows or []:
        if not isinstance(row, dict):
            continue
        role = row.get("role")
        if role == "user":
            text = content_text(row.get("content"))
            if not text:
                continue
            if out and not out[-1].reply and not out[-1].tools:
                out[-1] = out[-1]._replace(user=out[-1].user + "\n" + text)  # a steer or a queued message
            else:
                out.append(Exchange(text, "", ()))
        elif role == "assistant" and out:
            names = _tool_names(row)
            text = content_text(row.get("content"))
            out[-1] = out[-1]._replace(tools=out[-1].tools + tuple(names), reply=text or out[-1].reply)
        elif role == "tool" and out:
            name = row.get("tool_name") or row.get("name")
            if isinstance(name, str) and name and name not in out[-1].tools:
                out[-1] = out[-1]._replace(tools=out[-1].tools + (name,))
    return out


def _clip(text):
    return text if len(text) <= MAX_MESSAGE_CHARS else text[:MAX_MESSAGE_CHARS].rstrip() + " …"


def render(exchanges, words):
    """Model messages for the newest MAX_EXCHANGES answered exchanges under MAX_TOKENS, then the new words."""
    pairs = []
    for ex in exchanges:
        if not ex.reply:
            continue  # unanswered (failed, stopped, or the turn now running): skip, keep roles alternating
        done = sorted(set(ex.tools))
        reply = ("[did: %s]\n" % ", ".join(done[:8]) if done else "") + _clip(ex.reply)
        pairs.append(({"role": "user", "content": _clip(ex.user)}, {"role": "assistant", "content": reply}))
    pairs = pairs[-MAX_EXCHANGES:]
    budget = MAX_TOKENS
    kept = []
    for user, assistant in reversed(pairs):
        cost = tokens(user["content"]) + tokens(assistant["content"])
        if cost > budget:
            break
        budget -= cost
        kept.append((user, assistant))
    messages = [m for pair in reversed(kept) for m in pair]
    return messages + [{"role": "user", "content": _clip(words)}]


class History:
    """Per-chat recent exchanges. Seeded read-only through `reader(profile, home, sid) -> rows`, then kept current
    by the bridge's own turn completions (`record`). Re-read after RESEED_SECONDS without use or update."""

    def __init__(self, reader=None, clock=time.monotonic):
        self.reader, self.clock = reader, clock
        self.lock = threading.Lock()
        self.chats = OrderedDict()  # (profile, sid) -> [exchanges list, touched]

    def exchanges(self, chat):
        key = (chat.profile, chat.sid)
        with self.lock:
            entry = self.chats.get(key)
            if entry is not None and self.clock() - entry[1] < RESEED_SECONDS:
                self.chats.move_to_end(key)
                return list(entry[0])
        rows = []
        reader = self.reader
        if reader is not None:
            try:
                rows = reader(chat.profile, chat.home, chat.sid) or []
            except Exception:
                rows = []  # no history is better than no lane
        seeded = parse_rows(rows)[-(MAX_EXCHANGES + 1):]
        with self.lock:
            self.chats[key] = [seeded, self.clock()]
            self.chats.move_to_end(key)
            while len(self.chats) > MAX_CHATS:
                self.chats.popitem(last=False)
        return list(seeded)

    def record(self, chat, user, reply, tools=()):
        """A turn this bridge ran just finished. Only chats already seeded are updated: a chat seen for the first
        time is read from its transcript, which already holds an agent turn's rows."""
        if not (user or "").strip() or not (reply or "").strip():
            return
        key = (chat.profile, chat.sid)
        with self.lock:
            entry = self.chats.get(key)
            if entry is None:
                return
            entry[0] = (entry[0] + [Exchange(user.strip(), reply.strip(), tuple(tools))])[-(MAX_EXCHANGES + 1):]
            entry[1] = self.clock()

    def messages(self, chat, words):
        return render(self.exchanges(chat), words)


HISTORY = History()
