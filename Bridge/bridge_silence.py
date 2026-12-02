"""Hermes's "say nothing" markers, so the phone never shows or announces them.

A turn with nothing to tell the person (a background job checking in, a cron tick with no news, a subagent
result the parent already covered) ends on a marker such as `[SILENT]` or `NO_REPLY`. Hermes's own gateways
drop those replies (gateway/response_filters.py), but they stay in state.db as ordinary assistant rows, so the
bridge read them back as replies: 8 of 41 pushes in one two-day journal said only "[SILENT]".

This mirrors the parts of Hermes's rule that matter here, with the standard library only:
- a reply that is just a marker, however it is wrapped (`[SILENT]`, ``` fences, zero-width characters,
  `[ silent ]`), is silence;
- a reply that opens with a bracketed marker and adds a note (`[SILENT] nothing new this tick`) is silence,
  as Hermes treats it for autonomous turns;
- a marker alone on the last line of a real reply is dropped and the reply is kept.
A marker mentioned inside a sentence is prose and stays.
"""
import re
import unicodedata

MARKERS = frozenset({"[SILENT]", "SILENT", "NO_REPLY", "NO REPLY", "[静默]", "静默", "[沉默]", "沉默"})
BRACKETED = tuple(sorted(m for m in MARKERS if m.startswith("[")))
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


def is_marker(text):
    """True when `text` is exactly a silence marker (one line, any wrapping)."""
    if not isinstance(text, str) or not 0 < len(text.strip()) <= _CAP + 8:
        return False
    return _canonical(text) in MARKERS


def _lines(text):
    return [line for line in _format_free(text).strip().splitlines() if line.strip()]


def strip_trailing(text):
    """A real reply without a marker that closes it on its own line ("Done.\\n\\nNO_REPLY" -> "Done.")."""
    if not isinstance(text, str):
        return text
    lines = _lines(text)
    if len(lines) < 2 or not is_marker(lines[-1]):
        return text
    body = text.rstrip()
    cut = body.rfind(lines[-1].strip())
    return body[:cut].rstrip() if cut > 0 else text


def is_silent(text):
    """True when a whole reply means "nothing to tell the person"."""
    if not isinstance(text, str) or not text.strip():
        return False
    if is_marker(text) or is_marker(_unwrap(_format_free(text))):
        return True
    first = _canonical(_lines(text)[0])
    return first.startswith(BRACKETED)
