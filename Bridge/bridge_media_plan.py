"""Tier 2 of universal media: hand each model the part of a digest it can use.

Decided per turn, from the model that will run it:
- Native video (Gemini and other models whose catalog entry takes video): the model watches the small copy through
  Hermes's video_analyze (its 50 MB cap is why the digest makes one), with the contact sheets and timeline as backup.
- Images (Claude, GPT, Grok...): contact sheets attached as images within a token budget for the model's family,
  plus the timeline of screen text and speech.
- Text only (DeepSeek and friends): the timeline inline; any frame can be looked at on demand (hm_media.py `at`,
  then vision_analyze, which Hermes routes to an auxiliary vision model).
Every model gets the digest folder and the drill-down commands, so nothing depends on the first guess being right.

"Images" means what Hermes itself will do with an attached image (agent/image_routing.decide_image_input_mode):
when Hermes would describe images to the model in text anyway, the sheets are not attached.
"""
from __future__ import annotations

import json
import math
import os
import re
import shutil
import subprocess
import sys
import time
import uuid
from functools import lru_cache
from pathlib import Path

import bridge_digest

HM_MEDIA = Path(__file__).resolve().parent / "hm_media.py"


def _int_env(name, default):
    try:
        return int(os.environ.get(name) or default)
    except ValueError:
        return default


IMAGE_TOKENS = _int_env("HM_MEDIA_IMAGE_TOKENS", 10000)    # contact sheets attached per message, in image tokens
TEXT_CHARS = {"text": _int_env("HM_MEDIA_TEXT_CHARS", 40000), "images": 20000, "video": 16000}
WAIT_SECONDS = _int_env("HM_MEDIA_WAIT_SECONDS", 180)       # how long a turn waits for its digests before going


# ---------------------------------------------------------------- what the model can take

_CAPS = r"""
import json, os, sys
sys.path.insert(0, sys.argv[1])
model, provider = sys.argv[2], sys.argv[3]
out = {"model": model or None, "provider": provider or None}
try:
    from hermes_cli.config import load_config_readonly
    from hermes_cli.env_loader import load_hermes_dotenv
    load_hermes_dotenv(hermes_home=os.environ["HERMES_HOME"], load_external_secrets=False)
    cfg = load_config_readonly()
    block = cfg.get("model")
    if not model:
        model = block.get("default") if isinstance(block, dict) else (block if isinstance(block, str) else "")
        provider = provider or (block.get("provider") if isinstance(block, dict) else "") or ""
    out.update(model=model or None, provider=provider or None)
    from agent.image_routing import decide_image_input_mode
    out["images"] = decide_image_input_mode(provider or "", model or "", cfg)
    from agent.models_dev import get_model_info
    info = get_model_info(provider or "", model or "", allow_network=False, config=cfg)
    out["modalities"] = list(info.input_modalities) if info else None
    out["video_input"] = bool(info and "video" in info.input_modalities)
    # Can this turn watch a video through video_analyze? The tool must be on, and its model must take video: an
    # explicit auxiliary video/vision model is asked; "auto" follows the turn's own model at run time.
    tool = False
    try:
        from hermes_cli.tools_config import _get_platform_tools
        from tools.vision_tools import _configured_aux_model, check_video_requirements
        from toolsets import resolve_toolset
        disabled = (cfg.get("agent") or {}).get("disabled_toolsets") or []
        disabled = [disabled] if isinstance(disabled, str) else disabled
        enabled = _get_platform_tools(cfg, "cli")
        on = (check_video_requirements() and any("video_analyze" in resolve_toolset(n) for n in enabled)
              and not any(n == "video_analyze" or "video_analyze" in resolve_toolset(n) for n in disabled))
        if on:
            aux = cfg.get("auxiliary") or {}
            explicit = None
            for section in ("video", "vision"):
                block = aux.get(section) or {}
                if isinstance(block, dict) and ((block.get("provider") or "auto") != "auto" or block.get("model")):
                    explicit = block
                    break
            aux_model = _configured_aux_model(("video", "vision"), ("AUXILIARY_VIDEO_MODEL", "AUXILIARY_VISION_MODEL"))
            if explicit is None and not aux_model:
                tool = out["video_input"]
            else:
                from agent.auxiliary_client import aux_probe_mode, resolve_vision_provider_client
                with aux_probe_mode():
                    p, client, routed = resolve_vision_provider_client(model=aux_model)
                if client is not None and routed:
                    meta = get_model_info(p, routed, allow_network=False, config=cfg)
                    tool = bool(meta and "video" in meta.input_modalities)
    except Exception as e:
        out["video_tool_error"] = type(e).__name__
    out["video_tool"] = bool(tool)
    out["source"] = "hermes"
except Exception as e:
    out["error"] = type(e).__name__ + ": " + str(e)[:200]
print(json.dumps(out))
"""


def guess(model, provider=""):
    """Capabilities from the model's name, for when Hermes can't be asked. Unknown models are treated as text-only:
    the text digest works for every model, while images sent to a model that can't see them fail the turn."""
    name = ("%s/%s" % (provider or "", model or "")).lower()
    if "gemini" in name or "gemma-3" in name:
        return {"images": "native", "video_input": "gemini" in name}
    vision = ("claude", "gpt-4o", "gpt-4.1", "gpt-4.5", "gpt-5", "o3", "o4", "grok-4", "grok-2-vision", "llama-4",
              "pixtral", "qwen-vl", "qwen2.5-vl", "qwen3-vl", "mistral-medium", "mistral-small-3", "kimi-k2.5",
              "glm-4.5v", "glm-4.6v", "minimax-m2", "nova")
    if any(v in name for v in vision):
        return {"images": "native", "video_input": False}
    return {"images": "text", "video_input": False}


@lru_cache(maxsize=128)
def _probe(home, model, provider, generation):
    try:
        import hermes_cli
        root = str(Path(hermes_cli.__file__).resolve().parents[1])
        env = dict(os.environ, HERMES_HOME=str(home), HERMES_DISABLE_LAZY_INSTALLS="1")
        done = subprocess.run([sys.executable, "-c", _CAPS, root, model or "", provider or ""], capture_output=True,
                              text=True, timeout=20, env=env, cwd=root)
        return json.loads((done.stdout.strip().splitlines() or ["{}"])[-1])
    except Exception as exc:
        return {"error": type(exc).__name__}


def capabilities(home, model=None, provider=None, video_tool=None):
    """{"model", "provider", "images": "native"|"text", "video_input", "video_tool", "family", "source"}."""
    directory = Path(home)

    def mtime(name):
        try:
            return (directory / name).stat().st_mtime_ns
        except OSError:
            return None

    generation = (int(time.monotonic() // 300), mtime("config.yaml"), mtime(".env"))
    found = dict(_probe(str(directory), model or "", provider or "", generation))
    if found.get("source") != "hermes" or found.get("images") not in ("native", "text"):
        found.update(guess(found.get("model") or model, found.get("provider") or provider), source="guess")
    if video_tool is not None:
        found["video_tool"] = bool(video_tool)
    elif "video_tool" not in found:
        found["video_tool"] = False
    found["family"] = family(found.get("model"), found.get("provider"))
    return found


def family(model, provider=""):
    name = ("%s/%s" % (provider or "", model or "")).lower()
    for key, words in (("anthropic", ("claude", "anthropic")), ("google", ("gemini", "google", "gemma")),
                       ("openai", ("gpt", "openai", "/o1", "/o3", "/o4", "codex")), ("xai", ("grok", "xai"))):
        if any(w in name for w in words):
            return key
    return "other"


def tier(caps):
    """'video', 'images' or 'text': how this model will take a video."""
    if caps.get("video_input") and caps.get("video_tool"):
        return "video"
    if caps.get("images") == "native":
        return "images"
    return "text"


# ---------------------------------------------------------------- image budgets

def image_tokens(fam, width, height):
    """What one image costs a model family, by each provider's published rule (estimates; they change)."""
    if not width or not height:
        return 1600
    if fam == "anthropic":   # long edge to 1568 and about 1.15 MP, then (w*h)/750
        scale = min(1.0, 1568 / max(width, height), math.sqrt(1_150_000 / (width * height)))
        return int(width * scale * height * scale / 750) + 1
    if fam == "openai":      # high detail: fit 2048 square, short side 768, then 170 per 512 tile + 85
        scale = min(1.0, 2048 / max(width, height))
        w, h = width * scale, height * scale
        scale = min(1.0, 768 / min(w, h))
        w, h = w * scale, h * scale
        return 85 + 170 * math.ceil(w / 512) * math.ceil(h / 512)
    if fam == "google":      # 258 per 768x768 tile, one tile up to 384 px
        if width <= 384 and height <= 384:
            return 258
        return 258 * math.ceil(width / 768) * math.ceil(height / 768)
    return int(width * height / 750) + 1


def choose_previews(directory, fam, budget, slots, skip_kinds=("image",)):
    """Page, slide and render pictures of a file digest, as choose_sheets does for a video's sheets: the first
    pages first (they are in order), fewer when over budget, a single one smaller when still over."""
    facts = bridge_digest.file_facts(directory)
    if facts.get("kind") in skip_kinds:
        return [], 0, 0   # a photo is already attached as itself
    items = []
    for p in facts.get("previews") or []:
        path = Path(directory) / p["path"]
        try:
            from PIL import Image
            with Image.open(path) as im:
                w, h = im.size
        except Exception:
            continue
        items.append({"path": str(path), "width": w, "height": h, "scale": 1.0, "label": p["label"]})
    total = len(items)
    if not items or slots <= 0 or budget <= 0:
        return [], total, 0
    keep = min(len(items), slots)
    while keep > 1 and sum(image_tokens(fam, i["width"], i["height"]) for i in items[:keep]) > budget:
        keep -= 1
    chosen = items[:keep]
    cost = sum(image_tokens(fam, i["width"], i["height"]) for i in chosen)
    if cost > budget:
        one, scale = chosen[0], 1.0
        while scale > 0.25 and image_tokens(fam, int(one["width"] * scale), int(one["height"] * scale)) > budget:
            scale *= 0.85
        one["scale"] = round(scale, 3)
        cost = image_tokens(fam, int(one["width"] * scale), int(one["height"] * scale))
        if cost > budget:
            return [], total, 0
    return chosen, total, cost


def choose_sheets(data, fam, budget, slots):
    """Contact sheets to attach for one video: the overview (whole video) first. Over budget, fewer sheets
    (spread over the video); a single sheet still over budget is sent smaller. Returns (sheets, total, cost) where
    sheets are [{"path", "width", "height", "scale", "start", "end"}]."""
    sheets = data["sheets"].get("overview") or data["sheets"].get("sheets") or []
    total = len(sheets)
    if not sheets or slots <= 0 or budget <= 0:
        return [], total, 0
    items = []
    for sheet in sheets:
        w, h = sheet.get("size") or (1560, 1000)
        items.append({"path": str(data["dir"] / sheet["path"]), "width": w, "height": h, "scale": 1.0,
                      "start": sheet.get("start"), "end": sheet.get("end")})
    keep = min(len(items), slots)
    while keep > 1 and sum(image_tokens(fam, i["width"], i["height"]) for i in _spread(items, keep)) > budget:
        keep -= 1
    chosen = _spread(items, keep)
    cost = sum(image_tokens(fam, i["width"], i["height"]) for i in chosen)
    if cost > budget and chosen:
        one = chosen[0]
        scale = 1.0
        while scale > 0.25 and image_tokens(fam, int(one["width"] * scale), int(one["height"] * scale)) > budget:
            scale *= 0.85
        one["scale"] = round(scale, 3)
        cost = image_tokens(fam, int(one["width"] * scale), int(one["height"] * scale))
        if cost > budget:
            return [], total, 0
    return chosen, total, cost


def _spread(items, count):
    if count >= len(items):
        return list(items)
    if count <= 1:
        return items[:1]
    step = (len(items) - 1) / (count - 1)
    return [items[round(k * step)] for k in range(count)]


def stage_sheet(sheet, image_dir):
    """A copy of a contact sheet in the profile's image cache (where Hermes admits native images), resized when
    the budget asked for it. Hermes refuses a hard-linked attachment, so it is always a fresh file."""
    target = Path(image_dir) / ("hm_send_%s.jpg" % uuid.uuid4().hex[:12])
    if sheet.get("scale", 1.0) < 1.0:
        from PIL import Image
        with Image.open(sheet["path"]) as im:
            im = im.convert("RGB").resize((max(1, int(im.width * sheet["scale"])), max(1, int(im.height * sheet["scale"]))))
            im.save(target, "JPEG", quality=85)
    else:
        shutil.copyfile(sheet["path"], target)
    target.chmod(0o600)
    return target


# ---------------------------------------------------------------- the note

def command(*args):
    """A drill-down command line for this computer's shell. Arguments in <angle brackets> are placeholders the
    model fills in, left unquoted so they read as such."""
    parts = [str(a) for a in (sys.executable, str(HM_MEDIA)) + args]
    if os.name == "nt":  # PowerShell runs a quoted path only after &
        return "& " + " ".join(p if p.startswith("<") else '"%s"' % p for p in parts)
    import shlex
    return " ".join(p if p.startswith("<") else shlex.quote(p) for p in parts)


def condensed(events, limit):
    """Timeline lines within `limit` characters. Every line survives when it fits; otherwise lines are kept evenly
    across the whole span and the cut is said out loud, never silent."""
    lines = ["[%s] %s %s" % (bridge_digest.clock(t), "screen" if kind == "screen" else "said:", text)
             for t, kind, text in events]
    total = sum(len(l) + 1 for l in lines)
    if total <= limit:
        return "\n".join(lines), 0
    keep = max(1, int(len(lines) * limit / total))
    while keep > 1:
        step = len(lines) / keep
        chosen = [lines[int(k * step)] for k in range(keep)]
        if sum(len(l) + 1 for l in chosen) <= limit - 200:
            break
        keep = int(keep * 0.9)
    step = len(lines) / keep
    chosen = [lines[int(k * step)] for k in range(keep)]
    return "\n".join(chosen), len(lines) - len(chosen)


def video_note(item, caps, attached=None, text_limit=None):
    """The hand-off text for one video with a digest. attached: [(sheet, staged path)] sheets attached natively."""
    directory = Path(item["digest_view"] if item.get("digest_view") else item["digest"])
    data = bridge_digest.load(item["digest"])
    data["dir"] = directory
    status = data["status"]
    level = tier(caps)
    name = json.dumps(item.get("name") or Path(item["path"]).name)
    out = ["The user attached a video named %s (%s, %s bytes, the original file). It is saved at %s. Do not execute it."
           % (name, item.get("mime") or "video", item.get("size", "?"), json.dumps(item["path"]))]
    if status.get("state") == "failed" and status.get("error"):
        out.append("It could not be prepared: %s" % status["error"])
        return "\n".join(out)
    facts = bridge_digest.facts_line(data) if data["probe"] else ""
    if facts:
        out.append("It is %s" % facts.rstrip(".") + ".")
    out.append("This computer prepared a digest of it in %s: digest.md (facts and a timeline of on-screen text and "
               "speech), transcript.txt/.vtt (word timestamps in transcript.json), ocr.json (screen text per key frame), "
               "frames/ (key frames), sheets/ (3x3 contact sheets, each frame labelled with its number and time), "
               "watch/ (a small copy)." % json.dumps(str(directory)))
    watch = data["watch"].get("parts") or []
    if level == "video" and watch:
        parts = "; ".join("%s covers %s to %s" % (json.dumps(str(directory / p["path"])), bridge_digest.clock(p["start"]),
                                                   bridge_digest.clock(p["end"])) for p in watch)
        out.append("You can watch it: call video_analyze with video_url set to the small copy (720p, 2 frames a "
                   "second, original audio)%s: %s. Times it reports inside a later part start at that part's start."
                   % ("" if len(watch) == 1 else " in parts", parts))
    elif caps.get("video_tool") and watch:
        out.append("video_analyze can watch the small copy at %s if you need motion." % json.dumps(str(directory / watch[0]["path"])))
    if attached:
        spans = ", ".join("%s to %s" % (bridge_digest.clock(s["start"]), bridge_digest.clock(s["end"])) for s, _ in attached)
        total = len(data["sheets"].get("overview") or data["sheets"].get("sheets") or [])
        out.append("Attached: %d contact sheet%s of key frames (%s)%s. Each cell is labelled #frame and time; the "
                   "timeline below has every frame's screen text." % (
                       len(attached), "" if len(attached) == 1 else "s", spans,
                       "" if len(attached) >= total else ", %d of %d to fit the image budget" % (len(attached), total)))
    out.append("Look closer from the terminal: %s prints the exact frame at a time (an image path to look at with "
               "vision_analyze), its screen text and what is said around it; %s makes a contact sheet of a window; "
               "%s finds when a word is said or shown; %s prints the transcript." % (
                   command("at", directory, "<m:ss>"), command("frames", directory, "<from m:ss>", "<to m:ss>"),
                   command("search", directory, "<words>"), command("transcript", directory)))
    pending = [bridge_digest.LABELS.get(s, s) for s, state in (status.get("steps") or {}).items()
               if state in ("pending", "running")]
    if pending or status.get("state") not in ("done", "failed"):
        out.append("Still being prepared: %s (%s). Run %s before relying on the missing parts." % (
            ", ".join(pending) or "starting", status.get("label") or "", command("wait", directory)))
    events = bridge_digest.timeline(data)
    if events:
        limit = text_limit or TEXT_CHARS[level]
        body, dropped = condensed(events, limit)
        head = "Timeline (screen text and speech, from the digest):"
        if dropped:
            head = ("Timeline (screen text and speech; %d of %d lines shown, spread over the whole video; the rest "
                    "are in digest.md):" % (len(events) - dropped, len(events)))
        out += [head, body]
    else:
        out.append("Nothing was said and no screen text was found yet.")
    return "\n".join(out)


def file_note(item, caps, attached=None, text_limit=None):
    """The hand-off for a document, archive, 3D model, bio/chem file, data file or image with a digest."""
    directory = Path(item["digest_view"] if item.get("digest_view") else item["digest"])
    source = Path(item["digest"])
    status = bridge_digest.status(source)
    facts = bridge_digest.file_facts(source)
    name = json.dumps(item.get("name") or Path(item["path"]).name)
    kind = bridge_digest.KIND_WORDS.get(status.get("kind"), "file")
    out = ["The user attached a %s named %s (%s, %s bytes, the original file). It is saved at %s. Do not execute it."
           % (kind, name, item.get("mime") or "file", item.get("size", "?"), json.dumps(item["path"]))]
    if status.get("state") == "failed":
        out.append("It could not be prepared: %s" % (status.get("error") or "unknown reason"))
        return "\n".join(out)
    if status.get("state") != "done":
        out.append("Its digest is still being prepared (%s) in %s. Run %s, then read digest.md there." % (
            status.get("label") or "starting", json.dumps(str(directory)), command("wait", directory)))
        return "\n".join(out)
    if facts.get("summary"):
        out.append(facts["summary"])
    previews = facts.get("previews") or []
    out.append("This computer read it into %s: digest.md (all of it as Markdown: tables, sheet names, slide titles, "
               "page numbers%s)%s." % (json.dumps(str(directory)), ", text read from pictures" if (source / "ocr.json").exists() else "",
                                       ", previews/ (%s)" % ", ".join(p["label"] for p in previews[:8]) if previews else ""))
    if attached:
        out.append("Attached so you can see them: %s%s." % (", ".join(a for a in attached),
                                                         "" if len(attached) >= len(previews) else
                                                         " (%d of %d pictures, to fit the image budget)" % (len(attached), len(previews))))
    body = (source / "digest.md").read_text(errors="replace") if (source / "digest.md").is_file() else ""
    body = body.split("\n", 1)[1].strip() if body.startswith("# ") else body
    limit = text_limit or TEXT_CHARS[tier(caps)]
    if len(body) > limit:
        cut = body[:limit].rsplit("\n", 1)[0]
        out.append("Its content (the first %d of %d characters; the rest is in digest.md, read it before answering "
                   "about later parts):\n%s" % (len(cut), len(body), cut))
    elif body:
        out.append("Its content:\n" + body)
    return "\n".join(out)


FILEWORKS_TOOLS = ("pandoc", "soffice", "7zz", "7z", "qpdf", "mutool", "pdftoppm", "exiftool", "tesseract", "ffmpeg",
                   "yt-dlp", "duckdb", "f3d", "assimp", "mlx_whisper")


def fileworks_line():
    """Once per message: what is installed for file work, so a turn never installs packages mid-run."""
    py = bridge_digest.fileworks()
    if not py:
        return ""
    found = [t for t in FILEWORKS_TOOLS if bridge_digest.tool(t)]
    if bridge_digest.tool("7zz") and "7z" in found:
        found.remove("7z")
    return ("For any further work on these files use what is already installed here; don't install packages: "
            "`fileworks-python` (%s; Python 3.12 with MarkItDown, openpyxl, python-docx, python-pptx, PyMuPDF, "
            "pdfplumber, pandas, polars, DuckDB, pyarrow, h5py, Pillow with HEIF, rawpy, py7zr, trimesh, ezdxf, "
            "lib3mf, Biopython, pysam, anndata, scanpy, RDKit, pydicom, gemmi, geopandas, gpxpy, mutagen, PyAV, "
            "scenedetect), `markitdown FILE` for any document as Markdown, and %s." % (py, ", ".join(found) or "no other tools"))


def audio_note(item, caps, text_limit=None):
    """The hand-off for audio with a digest. A short voice memo keeps Hermes's own voice-note format."""
    directory = Path(item["digest_view"] if item.get("digest_view") else item["digest"])
    data = bridge_digest.load(item["digest"])
    status = data["status"]
    t = data["transcript"]
    segments = t.get("segments") or []
    name = json.dumps(item.get("name") or Path(item["path"]).name)
    text = " ".join(s["text"] for s in segments).strip()
    if text and len(text) <= 4000:
        return ("\"%s\"\n[User sent audio: %s]\n(Timestamped transcript: %s; digest: %s)" % (
            text, item["path"], json.dumps(str(directory / "transcript.txt")), json.dumps(str(directory))))
    reason = (t.get("audio") or {}).get("reason") or status.get("error")
    if not text:
        if status.get("state") not in ("done", "failed"):
            reason = "the transcript is still being made (%s); run %s to wait for it" % (
                status.get("label") or "starting", command("wait", directory))
        return ("The user sent an audio file named %s (%s) that could not be transcribed (%s). It is saved at the "
                "following local path. Use an appropriate available tool to read or process it; do not execute it. "
                "Local file path: %s" % (name, item.get("mime") or "audio", reason or "no transcript",
                                         json.dumps(item["path"])))
    body, dropped = condensed([(s["start"], "said", s["text"]) for s in segments], text_limit or TEXT_CHARS[tier(caps)])
    facts = bridge_digest.facts_line(data)
    return ("The user sent an audio file named %s (%s). It is saved at %s; do not execute it. It is %s Its digest is "
            "in %s (transcript.txt with times, transcript.vtt, word timestamps in transcript.json). Search it with %s.\n"
            "Transcript%s:\n%s" % (name, item.get("mime") or "audio", json.dumps(item["path"]), facts.rstrip(".") + ".",
                                   json.dumps(str(directory)), command("search", directory, "<words>"),
                                   " (%d of %d lines shown, spread over the whole recording)" % (
                                       len(segments) - dropped, len(segments)) if dropped else "", body))


def wait_all(items, timeout, on_progress=None, cancelled=None):
    """Wait for every item's digest, at most `timeout` seconds in all. on_progress(label) as labels change."""
    deadline = time.monotonic() + max(0, timeout)
    last = None
    while True:
        states = [bridge_digest.status(i["digest"]) for i in items]
        open_ = [s for s in states if not (s.get("version") == bridge_digest.VERSION and s.get("state") in ("done", "failed"))]
        if not open_:
            return True
        if cancelled and cancelled():
            return False
        current = open_[0].get("label")
        if len(items) > 1 and current:
            current = "%s (%d of %d)" % (current, len(items) - len(open_) + 1, len(items))
        if current and current != last and on_progress:
            last = current
            on_progress(current)
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.5)
