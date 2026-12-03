"""Hermes's "say nothing" markers, so the phone never shows or announces them.

A turn with nothing to tell the person (a background job checking in, a cron tick with no news, a subagent
result the parent already covered) ends on a marker such as `[SILENT]` or `NO_REPLY`. Hermes's own gateways
drop those replies (gateway/response_filters.py), but they stay in state.db as ordinary assistant rows, so the
bridge read them back as replies: 8 of 41 pushes in one two-day journal said only "[SILENT]".

This mirrors the parts of Hermes's rule that matter here, with the standard library only. There are two
strengths, because a person's own question must never lose its answer:
- Always (a chat someone is talking in): only a reply that is exactly an unmistakable token is silence
  (`[SILENT]`, `NO_REPLY`, `[静默]`, `[沉默]`, however wrapped: ``` fences, zero-width characters, `[ silent ]`).
  "Silent." or "No reply." as a whole answer is an answer, and so is `[SILENT] mode is on` followed by a list.
- `autonomous=True` (a cron job, a background result reporting back): also the bare words (`SILENT`, `no reply`),
  a marker alone on the first or last line, and a reply that opens with a bracketed marker and adds a note
  (`[SILENT] nothing new this tick`), as Hermes treats its own autonomous lanes.
A token alone on the last line of a real reply is dropped and the reply is kept. A marker mentioned inside a
sentence is prose and stays.
"""
import re
import unicodedata

MARKERS = frozenset({"[SILENT]", "SILENT", "NO_REPLY", "NO REPLY", "[静默]", "静默", "[沉默]", "沉默"})
BRACKETED = tuple(sorted(m for m in MARKERS if m.startswith("[")))
# Tokens no one writes as an answer: the bracketed forms and the underscore form.
STRICT = frozenset(BRACKETED) | {"NO_REPLY"}
_CAP = 32  # a marker-sized line; anything longer is prose
_PADDING = re.compile(r"\[\s+|\s+\]")
_EDGE = "*_~.,;:!?。！？、"


def _format_free(text):
    """Without zero-width and other invisible format characters (a BOM, U+200B, U+2060)."""
    return "".join(ch for ch in text if unicodedata.category(ch) != "Cf")


def _unwrap(text):
    """Peel a whole-value code fence, then symmetric inline backticks."""
    t = text.strip()
    if t.startswith("```") and t.endswith("```") and len(t) >= 6:
        inner = t[3:-3]
        if "\n" in inner:
            inner = inner.split("\n", 1)[1]
        t = inner.strip()
    while len(t) >= 2 and t[0] == "`" and t[-1] == "`":
        t = t.strip("`").strip()
    return t


def _canonical(text):
    t = " ".join(_unwrap(_format_free(text)).upper().split())
    t = _PADDING.sub(lambda m: m.group(0).strip(), t)
    return t.strip(_EDGE).strip()


def is_marker(text, strict=True):
    """True when `text` is exactly a silence marker (one line, any wrapping). `strict` accepts only the
    unmistakable tokens; otherwise the bare words count too."""
    if not isinstance(text, str) or not 0 < len(text.strip()) <= _CAP + 8:
        return False
    return _canonical(text) in (STRICT if strict else MARKERS)


def _lines(text):
    return [line for line in _format_free(text).strip().splitlines() if line.strip()]


def strip_trailing(text):
    """A real reply without a marker that closes it on its own line ("Done.\\n\\nNO_REPLY" -> "Done.")."""
    if not isinstance(text, str):
        return text
    lines = text.splitlines(keepends=True)
    while lines and not _format_free(lines[-1]).strip():
        lines.pop()
    if len(lines) < 2 or not is_marker(lines[-1]):
        return text
    return "".join(lines[:-1]).rstrip()


def is_silent(text, autonomous=False):
    """True when a whole reply means "nothing to tell the person". See the module notes for `autonomous`."""
    if not isinstance(text, str) or not text.strip():
        return False
    if is_marker(text, strict=not autonomous):
        return True
    if not autonomous:
        return False
    lines = _lines(text)
    if not lines:
        return False
    if is_marker(lines[0], strict=False) or is_marker(lines[-1], strict=False):
        return True
    return _canonical(lines[0]).startswith(BRACKETED)
