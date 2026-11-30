"""Tier 2 of universal media: NATIVE FIRST. Hand each model the original file whenever it can ingest that type,
and the digest only as backup, or as the primary input when it can't.

Two things decide it, per turn and per file:
1. What the model takes (`takes`): image, video, audio, pdf. Read from Hermes's model catalog (models.dev metadata),
   filled in by OVERRIDES where the catalog has no entry. An unknown model is taken as images plus text.
2. How this Hermes can put a file in front of the model (`deliver`), detected, not assumed:
   - "attach": a native attachment on prompt.submit. This Hermes admits images (PNG, JPEG, GIF, WebP, 10 a
     message); PDF, audio and video are admitted the day Hermes lists their types (open upstream PR #160119), and
     the bridge reads that list at run time.
   - "tool": Hermes hands the file to the same model through a tool. video_analyze does that for video (its model
     follows the turn's model when the auxiliary route is "auto"), up to 50 MB of base64 (about 37 MB raw).
   - "video_tool": audio for a model that hears audio and has video_analyze but no audio route: the original
     audio under a still frame (the digest's listening copy).
   - "pages": a PDF (or a document converted to one) for an image model when PDFs can't be attached: its pages as
     native images, which is what providers make of a PDF themselves.
   - None: no native route. The digest is the primary input.

Then, per file: the original natively when the model takes it (primary), the digest appended as backup context.
When the model can't take it: frames and pages to image models; transcript, screen text and scene captions to
text-only models; fileworks recipes for anything else. Every model gets the digest folder and drill-down commands.
"""
from __future__ import annotations

import fnmatch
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


IMAGE_TOKENS = _int_env("HM_MEDIA_IMAGE_TOKENS", 10000)    # images the bridge adds per message, in image tokens
PAGE_TOKENS = _int_env("HM_MEDIA_PAGE_TOKENS", 24000)      # a PDF's pages sent as the primary input
TEXT_CHARS = {"text": _int_env("HM_MEDIA_TEXT_CHARS", 40000), "images": 20000, "video": 16000}
WAIT_SECONDS = _int_env("HM_MEDIA_WAIT_SECONDS", 180)
# A model that can't read the file waits at most this long for a readable digest; the rest arrives as the agent works.
BACKUP_WAIT_SECONDS = _int_env("HM_MEDIA_BACKUP_WAIT_SECONDS", 25)
       # how long a turn waits for its digests before going
VIDEO_TOOL_BYTES = 37 * 1024 * 1024                         # video_analyze: 50 MB of base64
MODALITIES = ("image", "video", "audio", "pdf")

# Where Hermes's catalog has no entry (or a route the catalog doesn't know): what the model takes, and limits.
# First match wins; patterns are matched against "provider/model" and "model", case-insensitive.
OVERRIDES = [
    ("*deepseek-v4.1-flash*", {"takes": {"image"}}),
    ("*deepseek-v4-flash*", {"takes": {"image"}}),
    ("*deepseek-v4-pro*", {"takes": set()}),
    ("*deepseek-r1*", {"takes": set()}),
    ("*gemini*", {"takes": {"image", "video", "audio", "pdf"}, "max_images": 3000}),
    ("*claude*", {"takes": {"image", "pdf"}, "max_images": 100}),
    ("*gpt-4o-audio*", {"takes": {"audio"}}),
    ("*gpt-4o*", {"takes": {"image"}}),
    ("*gpt-5*", {"takes": {"image", "pdf"}}),
    ("*grok-4*", {"takes": {"image"}}),
]

_CAPS = r"""
import json, os, sys, importlib.util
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
    out["context_window"] = info.context_window if info else None
    out["video_input"] = bool(info and "video" in info.input_modalities)
    # What this Hermes admits as a native attachment: images today; PDF, audio and video when Hermes adds them.
    try:
        from gateway.session_ingress_media import _ATTACHMENT_MIMES, _ATTACHMENT_LIMIT
        out["hermes_mimes"] = sorted(_ATTACHMENT_MIMES)
        out["hermes_attachment_limit"] = int(_ATTACHMENT_LIMIT)
    except Exception:
        out["hermes_mimes"] = []
    try:
        from gateway.platforms.base import get_inbound_media_max_bytes
        out["hermes_message_bytes"] = int(get_inbound_media_max_bytes())
    except Exception:
        pass
    out["audio_tool"] = bool(importlib.util.find_spec("tools.audio_tools")) or hasattr(
        __import__("tools.vision_tools", fromlist=["x"]), "audio_analyze_tool")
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
        out["video_tool_on"] = bool(on)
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
                tool = "follows-model"
            else:
                from agent.auxiliary_client import aux_probe_mode, resolve_vision_provider_client
                with aux_probe_mode():
                    p, client, routed = resolve_vision_provider_client(model=aux_model)
                if client is not None and routed:
                    meta = get_model_info(p, routed, allow_network=False, config=cfg)
                    tool = bool(meta and "video" in meta.input_modalities)
    except Exception as e:
        out["video_tool_error"] = type(e).__name__
    out["video_tool"] = tool
    out["source"] = "hermes"
except Exception as e:
    out["error"] = type(e).__name__ + ": " + str(e)[:200]
print(json.dumps(out))
"""


def override_for(model, provider=""):
    names = ["%s/%s" % ((provider or "").lower(), (model or "").lower()), (model or "").lower()]
    for pattern, values in OVERRIDES:
        if any(fnmatch.fnmatch(n, pattern) for n in names):
            return values
    return None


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


def build(found):
    """The capability table for one model from what Hermes reported (or failed to): see the module docstring."""
    model, provider = found.get("model"), found.get("provider")
    hermes = found.get("source") == "hermes"
    catalog = found.get("modalities")
    override = override_for(model, provider) or {}
    if catalog is not None:
        # The catalog and what we know about the route together: a provider route's entry can lag the model.
        takes = {m for m in catalog if m in MODALITIES} | set(override.get("takes") or ())
    elif "takes" in override:
        takes = set(override["takes"])
    else:
        takes = {"image"}                      # unknown model: images plus text, ask nothing
    # Images are attached to any model that takes them. Whether Hermes then shows them as pictures or describes
    # them in text (agent.image_input_mode, an explicit auxiliary vision model) is Hermes's own setting.
    images = "native" if "image" in takes else "text"
    mimes = set(found.get("hermes_mimes") or (["image/png", "image/jpeg", "image/gif", "image/webp"] if not hermes else []))
    admits = {"image": any(m.startswith("image/") for m in mimes), "pdf": "application/pdf" in mimes,
              "video": any(m.startswith("video/") for m in mimes), "audio": any(m.startswith("audio/") for m in mimes)}
    tool = found.get("video_tool")
    video_tool = (tool == "follows-model" and "video" in takes) or tool is True
    deliver = {
        "image": "attach" if images == "native" and admits["image"] else None,
        "video": "attach" if "video" in takes and admits["video"] else "tool" if video_tool and "video" in takes else None,
        "audio": ("attach" if "audio" in takes and admits["audio"] else "tool" if "audio" in takes and found.get("audio_tool")
                  else "video_tool" if "audio" in takes and video_tool else None),
        "pdf": "attach" if "pdf" in takes and admits["pdf"] else "pages" if images == "native" and admits["image"] else None,
    }
    limit = int(found.get("hermes_attachment_limit") or 10)
    caps = {"model": model, "provider": provider, "source": found.get("source") or "none", "takes": sorted(takes),
            "images": images, "deliver": deliver,
            "max_images": min(limit, int(override.get("max_images") or limit)),
            "max_message_bytes": int(found.get("hermes_message_bytes") or 128 * 1024 * 1024),
            "video_tool_bytes": VIDEO_TOOL_BYTES, "family": family(model, provider),
            # Older names, kept for the callers and tests that read them.
            "video_input": "video" in takes, "video_tool": bool(video_tool)}
    return caps


def capabilities(home, model=None, provider=None):
    """The capability table for the model a turn runs (see build)."""
    directory = Path(home)

    def mtime(name):
        try:
            return (directory / name).stat().st_mtime_ns
        except OSError:
            return None

    generation = (int(time.monotonic() // 300), mtime("config.yaml"), mtime(".env"))
    found = dict(_probe(str(directory), model or "", provider or "", generation))
    if found.get("source") != "hermes":
        found.update(model=found.get("model") or model, provider=found.get("provider") or provider, source="guess")
    return build(found)


def guess(model, provider=""):
    """The table for a model Hermes can't be asked about (name and OVERRIDES only)."""
    return build({"model": model, "provider": provider, "source": "guess"})


def family(model, provider=""):
    name = ("%s/%s" % (provider or "", model or "")).lower()
    for key, words in (("anthropic", ("claude", "anthropic")), ("google", ("gemini", "google", "gemma")),
                       ("openai", ("gpt", "openai", "/o1", "/o3", "/o4", "codex")), ("xai", ("grok", "xai"))):
        if any(w in name for w in words):
            return key
    return "other"


def deliver(caps, modality):
    return (caps.get("deliver") or {}).get(modality)


def tier(caps):
    """How much of the digest's text goes inline: 'video' (watches natively), 'images' (sees pictures), 'text'."""
    if deliver(caps, "video") or (caps.get("video_input") and caps.get("video_tool") and "deliver" not in caps):
        return "video"
    if deliver(caps, "image") or (caps.get("images") == "native" and "deliver" not in caps):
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
    """A copy of a picture in the profile's image cache (where Hermes admits native images), always a JPEG (the
    submit path forwards JPEG natives) and resized when the budget asked for it. Hermes refuses a hard-linked
    attachment, so it is always a fresh file."""
    from PIL import Image
    target = Path(image_dir) / ("hm_send_%s.jpg" % uuid.uuid4().hex[:12])
    with Image.open(sheet["path"]) as im:
        im = im.convert("RGB")
        scale = sheet.get("scale", 1.0)
        if scale < 1.0:
            im = im.resize((max(1, int(im.width * scale)), max(1, int(im.height * scale))))
        im.save(target, "JPEG", quality=90)
    target.chmod(0o600)
    return target


def stage_original(path, image_dir):
    """The original file itself, copied (never linked) where Hermes admits native attachments."""
    target = Path(image_dir) / ("hm_send_%s%s" % (uuid.uuid4().hex[:12], Path(path).suffix.lower()))
    shutil.copyfile(path, target)
    target.chmod(0o600)
    return target


# ---------------------------------------------------------------- native first: what goes to the model

VIDEO_TOOL_EXT = {".mp4", ".webm", ".mov", ".avi", ".mkv", ".mpeg", ".mpg"}
ORIGINAL_MIME = {".pdf": "application/pdf"}


def _kind(item):
    return bridge_digest.status(item["digest"]).get("kind") if item.get("digest") else None


def plan_attachments(media, caps, slots=None):
    """What goes to the model natively for the digested files in `media`, in priority order:
    1. originals the model takes (a video, a PDF, an audio file) when this Hermes can attach them: primary;
    2. a PDF's pages (or a document's, converted) as images for an image model that can't get the PDF: primary;
    3. contact sheets of a video: primary for an image model without video, backup for a video model;
    4. renders of 3D models, molecules, maps, scans: backup.
    Returns [{"source", "mime", "label", "for", "role": "primary"|"backup", "what", "scale"}]. Photos the user sent
    are not here: they are attached as themselves by the photo path."""
    room = caps.get("max_images", 10) if slots is None else slots
    fam = caps.get("family")
    out = []
    items = [m for m in media if m.get("digest") and not m.get("sheet_of") and not m.get("copy_of")
             and bridge_digest.status(m["digest"]).get("state") == "done"]

    def add(entry):
        nonlocal room
        if room > 0:
            out.append(entry)
            room -= 1

    for item in items:
        kind, ext = _kind(item), Path(item["path"]).suffix.lower()
        size = item.get("size") or 0
        if kind == "video" and deliver(caps, "video") == "attach" and size <= caps.get("max_message_bytes", 1 << 27):
            add({"source": item["path"], "mime": item.get("mime") or "video/mp4", "label": "the video itself",
                 "for": item["path"], "role": "primary", "what": "original"})
        elif kind == "audio" and deliver(caps, "audio") == "attach" and size <= caps.get("max_message_bytes", 1 << 27):
            add({"source": item["path"], "mime": item.get("mime") or "audio/mpeg", "label": "the audio itself",
                 "for": item["path"], "role": "primary", "what": "original"})
        elif kind == "document":
            facts = bridge_digest.file_facts(item["digest"])
            pdf = item["path"] if ext == ".pdf" else (str(Path(item["digest"]) / facts["converted_pdf"])
                                                      if facts.get("converted_pdf") else None)
            if pdf and deliver(caps, "pdf") == "attach":
                add({"source": pdf, "mime": "application/pdf", "label": "the PDF itself" if ext == ".pdf" else
                     "the document as a PDF", "for": item["path"], "role": "primary", "what": "original"})
            elif deliver(caps, "pdf") == "pages":
                chosen, _total, _cost = choose_previews(item["digest"], fam, PAGE_TOKENS, room)
                for page in chosen:
                    add({"source": page["path"], "mime": "image/jpeg", "label": page["label"], "for": item["path"],
                         "role": "primary", "what": "page", "scale": page.get("scale", 1.0)})
    if deliver(caps, "image"):
        budget = IMAGE_TOKENS // max(1, sum(1 for i in items if _kind(i) == "video"))
        for item in items:
            if _kind(item) != "video":
                continue
            role = "backup" if deliver(caps, "video") else "primary"
            data = bridge_digest.load(item["digest"])
            chosen, _total, _cost = choose_sheets(data, fam, budget, room)
            for sheet in chosen:
                add({"source": sheet["path"], "mime": "image/jpeg", "label": "contact sheet %s to %s" % (
                    bridge_digest.clock(sheet.get("start")), bridge_digest.clock(sheet.get("end"))), "for": item["path"],
                    "role": role, "what": "sheet", "scale": sheet.get("scale", 1.0),
                    "start": sheet.get("start"), "end": sheet.get("end")})
        for item in items:
            if _kind(item) in ("model3d", "bio", "data", "archive"):
                chosen, _total, _cost = choose_previews(item["digest"], fam, IMAGE_TOKENS // 2, room)
                for render in chosen:
                    add({"source": render["path"], "mime": "image/jpeg", "label": render["label"], "for": item["path"],
                         "role": "backup", "what": "render", "scale": render.get("scale", 1.0)})
    return out


# ---------------------------------------------------------------- scene captions for text-only models

_CAPTION = r"""
import asyncio, json, os, sys
sys.path.insert(0, sys.argv[1])
from hermes_cli.env_loader import load_hermes_dotenv
load_hermes_dotenv(hermes_home=os.environ["HERMES_HOME"], load_external_secrets=False)
from tools.vision_tools import vision_analyze_tool
prompt = ("This is a contact sheet of video frames; each cell is labelled #number and time underneath. For every "
          "cell write one line, '#number: what is visible (people, places, actions, on-screen text)'. Nothing else.")
out = {}
for path in sys.argv[2:]:
    try:
        raw = asyncio.run(vision_analyze_tool(path, prompt))
        data = json.loads(raw) if isinstance(raw, str) and raw.strip().startswith("{") else {"analysis": raw}
        out[path] = data.get("analysis") or ""
    except Exception as e:
        out[path] = ""
print(json.dumps(out))
"""


def _caption_sheets(home, paths, timeout=240):
    """{sheet path: text} from the profile's own vision model (Hermes's vision_analyze). Empty when it can't."""
    try:
        import hermes_cli
        root = str(Path(hermes_cli.__file__).resolve().parents[1])
        env = dict(os.environ, HERMES_HOME=str(home), HERMES_DISABLE_LAZY_INSTALLS="1")
        done = subprocess.run([sys.executable, "-c", _CAPTION, root, *map(str, paths)], capture_output=True, text=True,
                              timeout=timeout, env=env, cwd=root)
        return json.loads((done.stdout.strip().splitlines() or ["{}"])[-1])
    except Exception:
        return {}


def ensure_captions(home, digest_dir):
    """One line per key frame describing the scene, for a model that can see nothing: the overview sheets go to the
    profile's vision model once and the answer is kept in the digest (captions.json) for every later send."""
    digest_dir = Path(digest_dir)
    target = digest_dir / "captions.json"
    if target.is_file():
        return bridge_digest._read_json(target, {}) or {}
    data = bridge_digest.load(digest_dir)
    sheets = (data["sheets"].get("overview") or data["sheets"].get("sheets") or [])[:4]
    if not sheets:
        return {}
    answers = _caption_sheets(home, [digest_dir / s["path"] for s in sheets])
    captions = {}
    for text in answers.values():
        for line in str(text or "").splitlines():
            m = re.match(r"\s*[-*]?\s*#?(\d+)\s*[:.)-]\s*(.+)", line)
            if m:
                captions[m.group(1)] = m.group(2).strip()[:300]
    if captions:
        bridge_digest._write_json(target, captions)
    return captions


# ---------------------------------------------------------------- the note

def command(*args):
    """A drill-down command line for this computer's shell. Arguments in <angle brackets> are placeholders the
    model fills in, left unquoted so they read as such."""
    parts = [str(a) for a in (sys.executable, str(HM_MEDIA)) + args]
    if os.name == "nt":  # PowerShell runs a quoted path only after &
        return "& " + " ".join(p if p.startswith("<") else '"%s"' % p for p in parts)
    import shlex
    return " ".join(p if p.startswith("<") else shlex.quote(p) for p in parts)


WORDS = {"screen": "screen", "said": "said:", "scene": "scene:"}


def condensed(events, limit):
    """Timeline lines within `limit` characters. Every line survives when it fits; otherwise lines are kept evenly
    across the whole span and the cut is said out loud, never silent."""
    lines = ["[%s] %s %s" % (bridge_digest.clock(t), WORDS.get(kind, kind), text) for t, kind, text in events]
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


def _mb(n):
    return "%.1f MB" % ((n or 0) / 1e6)


def video_note(item, caps, attached=None, text_limit=None):
    """One video. Primary: the video itself when the model takes video (attached, or through video_analyze on the
    original); contact sheets for an image model; the timeline for a text model. The rest is backup.
    attached: plan_attachments entries for this video."""
    attached = [a for a in attached or [] if isinstance(a, dict)]
    directory = Path(item["digest_view"] if item.get("digest_view") else item["digest"])
    data = bridge_digest.load(item["digest"])
    data["dir"] = directory
    status = data["status"]
    name = json.dumps(item.get("name") or Path(item["path"]).name)
    size = item.get("size") or 0
    out = ["The user attached a video named %s (%s, %s bytes, the original file). It is saved at %s. Do not execute it."
           % (name, item.get("mime") or "video", item.get("size", "?"), json.dumps(item["path"]))]
    route = deliver(caps, "video")
    watch = data["watch"].get("parts") or []
    sheets = [a for a in attached if a.get("what") == "sheet"]
    if route == "attach" and any(a.get("what") == "original" for a in attached):
        out.append("PRIMARY: the video itself is attached, the original at full quality. Watch it first.")
    elif route == "tool":
        if size <= caps.get("video_tool_bytes", VIDEO_TOOL_BYTES) and Path(item["path"]).suffix.lower() in VIDEO_TOOL_EXT:
            out.append("PRIMARY: watch the original first: call video_analyze with video_url set to %s (the file "
                       "itself, full quality, with its sound)." % json.dumps(item["path"]))
        elif watch:
            parts = "; ".join("%s covers %s to %s" % (json.dumps(str(directory / p["path"])), bridge_digest.clock(p["start"]),
                                                       bridge_digest.clock(p["end"])) for p in watch)
            why = ("the original is %s, over video_analyze's 50 MB limit" % _mb(size)) if size > caps.get(
                "video_tool_bytes", VIDEO_TOOL_BYTES) else "video_analyze can't read this container"
            out.append("PRIMARY: watch it with video_analyze. %s, so use the copy made for it (720p, 2 frames a "
                       "second, original sound)%s: %s. Times inside a later part start at that part's start." % (
                           why[0].upper() + why[1:], " in parts" if len(watch) > 1 else "", parts))
    elif sheets:
        out.append("PRIMARY (this model can't take video): %d contact sheet%s of its key frames (%s), each cell "
                   "labelled #frame and time, and the timeline below." % (
                       len(sheets), "" if len(sheets) == 1 else "s", ", ".join(a["label"] for a in sheets)))
    else:
        out.append("PRIMARY (this model can't see video or pictures): the timeline below, made on this computer: "
                   "what is said, the text on screen, and a description of each scene.")
    if status.get("state") == "failed" and status.get("error"):
        out.append("Its digest could not be made: %s" % status["error"])
        return "\n".join(out)
    backup = ["BACKUP (prepared on this computer, use it to check or go deeper):"]
    facts = bridge_digest.facts_line(data) if data["probe"] else ""
    if facts:
        backup.append("It is %s" % facts.rstrip(".") + ".")
    if route and sheets:
        backup.append("Also attached: %s." % ", ".join(a["label"] for a in sheets))
    backup.append("The digest is in %s: digest.md (facts and a timeline of screen text and speech), transcript.txt/.vtt "
                  "(word timestamps in transcript.json), ocr.json, frames/ (each key frame's time is in its file name), "
                  "sheets/, watch/." % json.dumps(str(directory)))
    backup.append("Look closer from the terminal: %s prints the exact frame at a time (an image path for "
                  "vision_analyze), its screen text and what is said around it; %s makes a contact sheet of a window; "
                  "%s finds when a word is said or shown; %s prints the transcript." % (
                      command("at", directory, "<m:ss>"), command("frames", directory, "<from m:ss>", "<to m:ss>"),
                      command("search", directory, "<words>"), command("transcript", directory)))
    pending = [bridge_digest.LABELS.get(s, s) for s, state in (status.get("steps") or {}).items()
               if state in ("pending", "running")]
    if pending or status.get("state") not in ("done", "failed"):
        backup.append("Still being prepared: %s (%s). Run %s before relying on the missing parts." % (
            ", ".join(pending) or "starting", status.get("label") or "", command("wait", directory)))
    events = bridge_digest.timeline(data)
    if events:
        limit = text_limit or TEXT_CHARS[tier(caps)]
        body, dropped = condensed(events, limit)
        head = "Timeline (screen text, speech%s):" % (", scenes" if data.get("captions") else "")
        if dropped:
            head = ("Timeline (%d of %d lines, spread over the whole video; the rest are in digest.md):"
                    % (len(events) - dropped, len(events)))
        backup += [head, body]
    else:
        backup.append("Nothing was said and no screen text was found yet.")
    if out[-1].startswith("PRIMARY (this model can't see"):
        backup[0] = "From the digest:"
    return "\n".join(out + backup)


def file_note(item, caps, attached=None, text_limit=None):
    """A document, archive, 3D model, bio/chem file, data file or image with a digest. Primary: the PDF itself when
    the model reads PDFs and Hermes can attach one, else its pages as images for an image model, else the
    digest's text. attached: plan_attachments entries for this file."""
    attached = [a for a in attached or [] if isinstance(a, dict)]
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
    originals = [a for a in attached if a.get("what") == "original"]
    pages = [a for a in attached if a.get("what") == "page"]
    renders = [a for a in attached if a.get("what") == "render"]
    total_pages = facts.get("pages") or facts.get("slides")
    text_primary = False
    if originals:
        out.append("PRIMARY: %s is attached, at full quality. Read it first." % originals[0]["label"])
    elif pages:
        out.append("PRIMARY: its %s attached as images at full size (%s%s). Read them first." % (
            "slides are" if pages[0]["label"].startswith("slide") else "pages are",
            ", ".join(a["label"] for a in pages),
            "" if not total_pages or len(pages) >= total_pages else "; %d of %d, the rest are in the text below" % (
                len(pages), total_pages)))
    else:
        text_primary = True
    if facts.get("summary"):
        out.append(facts["summary"])
    previews = facts.get("previews") or []
    if renders:
        out.append("Also attached: %s." % ", ".join(a["label"] for a in renders))
    out.append("%sThis computer read it into %s: digest.md (all of it as Markdown: tables, sheet names, slide titles, "
               "page numbers%s)%s." % ("" if text_primary else "BACKUP: ", json.dumps(str(directory)),
                                       ", text read from pictures" if (source / "ocr.json").exists() else "",
                                       ", previews/ (%s)" % ", ".join(p["label"] for p in previews[:10]) if previews else ""))
    body = (source / "digest.md").read_text(errors="replace") if (source / "digest.md").is_file() else ""
    body = body.split("\n", 1)[1].strip() if body.startswith("# ") else body
    limit = text_limit or TEXT_CHARS[tier(caps)]
    label = "PRIMARY, its content" if text_primary else "Its text, as backup"
    if len(body) > limit:
        cut = body[:limit].rsplit("\n", 1)[0]
        out.append("%s (the first %d of %d characters; the rest is in digest.md, read it before answering about "
                   "later parts):\n%s" % (label, len(cut), len(body), cut))
    elif body:
        out.append("%s:\n%s" % (label, body))
    return "\n".join(out)


def audio_note(item, caps, attached=None, text_limit=None):
    """Audio. Primary: the audio itself when the model hears audio (attached, an audio tool, or the listening copy
    through video_analyze for a model that hears sound in video); otherwise the transcript. A short voice memo
    keeps Hermes's own voice-note format."""
    attached = [a for a in attached or [] if isinstance(a, dict)]
    directory = Path(item["digest_view"] if item.get("digest_view") else item["digest"])
    data = bridge_digest.load(item["digest"])
    status = data["status"]
    t = data["transcript"]
    segments = t.get("segments") or []
    name = json.dumps(item.get("name") or Path(item["path"]).name)
    text = " ".join(s["text"] for s in segments).strip()
    route = deliver(caps, "audio")
    listen = data["watch"].get("parts") or []
    primary = None
    if route == "attach" and any(a.get("what") == "original" for a in attached):
        primary = "PRIMARY: the audio file itself is attached, the original. Listen to it first."
    elif route == "tool":
        primary = "PRIMARY: listen to the original first with audio_analyze on %s." % json.dumps(item["path"])
    elif route == "video_tool" and listen:
        primary = ("PRIMARY: listen to it first: call video_analyze with video_url set to %s (the original sound "
                   "under a still picture, made so video_analyze can take it)%s." % (
                       json.dumps(str(directory / listen[0]["path"])),
                       "; later parts: " + ", ".join(json.dumps(str(directory / p["path"])) for p in listen[1:])
                       if len(listen) > 1 else ""))
    if primary is None and text and len(text) <= 4000:
        return ("\"%s\"\n[User sent audio: %s]\n(Timestamped transcript: %s; digest: %s)" % (
            text, item["path"], json.dumps(str(directory / "transcript.txt")), json.dumps(str(directory))))
    head = "The user sent an audio file named %s (%s). It is saved at %s; do not execute it." % (
        name, item.get("mime") or "audio", json.dumps(item["path"]))
    if not text:
        reason = (t.get("audio") or {}).get("reason") or status.get("error")
        if status.get("state") not in ("done", "failed"):
            reason = "the transcript is still being made (%s); run %s to wait for it" % (
                status.get("label") or "starting", command("wait", directory))
        if primary:
            return "\n".join([head, primary, "BACKUP: no transcript (%s)." % (reason or "none")])
        return ("The user sent an audio file named %s (%s) that could not be transcribed (%s). It is saved at the "
                "following local path. Use an appropriate available tool to read or process it; do not execute it. "
                "Local file path: %s" % (name, item.get("mime") or "audio", reason or "no transcript",
                                         json.dumps(item["path"])))
    body, dropped = condensed([(s["start"], "said", s["text"]) for s in segments], text_limit or TEXT_CHARS[tier(caps)])
    facts = bridge_digest.facts_line(data)
    lines = [head]
    if primary:
        lines.append(primary)
    lines.append("%sIt is %s Its digest is in %s (transcript.txt with times, transcript.vtt, word timestamps in "
                 "transcript.json). Search it with %s." % ("BACKUP: " if primary else "", facts.rstrip(".") + ".",
                                                           json.dumps(str(directory)), command("search", directory, "<words>")))
    lines.append("Transcript%s:\n%s" % (" (%d of %d lines shown, spread over the whole recording)" % (
        len(segments) - dropped, len(segments)) if dropped else "", body))
    return "\n".join(lines)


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
