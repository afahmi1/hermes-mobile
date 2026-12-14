#!/usr/bin/env python3
"""Render one continuous Prometheus composition at each store size, then slice it."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parents[2]
# Use the tracked case for manifest keys even when macOS accepts tools/StoreArt.
HERE = ROOT / "Tools/StoreArt"
OUT = ROOT / "docs/store"
SRC = HERE / "sources"
ICON = ROOT / "App/Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png"
W = 1206
SIZES = {"1206x2622": (1206, 2622), "1320x2868": (1320, 2868)}
PANELS = ["01-hermes", "02-live", "03-approval", "04-status", "05-model", "06-attach"]


def verify_sources():
    pins = json.loads((HERE / "sources.json").read_text())
    files = [ICON, *SRC.glob("*.png")]
    if len(files) != 7 or len(pins) != len(files):
        raise ValueError("Expected six captures and the Firebringer icon")
    for path in files:
        if hashlib.sha256(path.read_bytes()).hexdigest() != pins.get(path.relative_to(ROOT).as_posix()):
            raise ValueError(f"Unverified source: {path.name}")
        with Image.open(path) as image:
            if path != ICON and image.size != (1320, 2868):
                raise ValueError(f"Unexpected display size: {path.name}")


def phone(name, top, width=1024):
    src = (SRC / (name + ".png")).as_uri()
    return f'<div class="phone" style="top:{top}px;width:{width}px"><img src="{src}"></div>'


def card(name, rect, top, width, radius):
    x, y, w, h = rect
    scale = width / w
    src = (SRC / (name + ".png")).as_uri()
    return f'''<div class="card" style="top:{top}px;width:{width}px;height:{h*scale}px;border-radius:{radius}px">
      <img src="{src}" style="width:{1320*scale}px;left:{-x*scale}px;top:{-y*scale}px"></div>'''


def headline(label, copy, top, size=166):
    return f'''<header style="top:{top}px"><div>{label}</div>
      <h1 style="font-size:{size}px">{copy}</h1></header>'''


def trails():
    # A bundle of continuous lines echoes the sweep of the Firebringer's arm.
    paths = []
    for i in range(19):
        paths.append(f'<path transform="translate(0 {i*18})" d="M 800 995 C 1590 1270 1620 500 2210 695 S 2940 2700 3830 1580 S 4460 380 5060 914 S 5670 2090 6300 1500 S 6930 710 7430 950" />')
    return f'<svg width="{6*W}" height="2622" fill="none" stroke="#e2582b" stroke-width="6">{"".join(paths)}</svg>'


def layout(height, zoom):
    low = height - 2622
    cards = [
        headline("Prometheus", "<b>Hermes Agent</b><br>in your pocket.", 123, 150)
        + f'<img class="hero" src="{ICON.as_uri()}">'
        + phone("chats-dark", 1280, 1010),
        phone("steps", -405 + low, 1040)
        + headline("Live replies", "<b>Watch</b> each<br>step unfold.", 1990 + low),
        headline("Approvals", "<b>Allow</b> it once.<br>Or say no.", 158, 157)
        + card("approval-light", (35, 1364, 1250, 1466), 920, 1080, 119),
        headline("Status", "<b>See</b> what’s<br>running.", 148, 179)
        + phone("status-dark", 834, 1036),
        phone("picker", -412 + low, 1054)
        + headline("Model &amp; effort", "<b>Pick</b> a model<br>for each chat.", 2000 + low, 153),
        headline("Attachments", "<b>Send</b> a file.<br>Scan a page.", 148, 163)
        + card("plus", (29, 2071, 740, 676), 990, 1040, 148)
        + f'<footer><img src="{ICON.as_uri()}">Prometheus</footer>',
    ]
    body = "".join(f'<section class="p{i}">{card}</section>' for i, card in enumerate(cards, 1))
    return f'''<!doctype html><meta charset="utf-8"><style>
    @font-face {{ font-family:SF; src:url(file:///System/Library/Fonts/SFNS.ttf); font-weight:1 1000 }}
    @font-face {{ font-family:Mono; src:url(file:///System/Library/Fonts/SFNSMono.ttf); font-weight:1 1000 }}
    * {{margin:0;box-sizing:border-box}}
    body {{zoom:{zoom};position:relative;display:flex;width:{6*W}px;height:{height}px;
      overflow:hidden;background:#0f0f0e;color:#ebe7de;text-rendering:geometricPrecision}}
    svg {{position:absolute;inset:0}}
    section {{position:relative;width:{W}px;height:100%;overflow:hidden}}
    header {{position:absolute;left:88px;white-space:nowrap}}
    header div {{font:600 37px Mono;letter-spacing:.105em;text-transform:uppercase;
      display:flex;align-items:center;gap:23px;margin-bottom:45px;color:#abbbbc}}
    header div:before {{content:"";width:28px;height:28px;border-radius:50%;background:#f4b21f}}
    h1 {{font:660 166px/.97 SF;letter-spacing:-.04em}}
    b {{color:#5fa4b9;font-weight:inherit}}
    .hero {{position:absolute;top:520px;left:0;width:1024px;mask-image:linear-gradient(transparent,black 9%,black 83%,transparent 99%), linear-gradient(to right,black 98%,transparent); mask-composite:intersect}}
    .phone {{position:absolute;left:50%;transform:translateX(-50%);border-radius:13.4% / 6.17%;
      box-shadow:0 0 0 17px #050505,0 0 0 20px #777775,0 0 0 25px #303031,
      0 32px 75px 15px #0008;overflow:hidden}}
    .phone img {{display:block;width:100%}}
    .card {{position:absolute;left:50%;transform:translateX(-50%);overflow:hidden;
      box-shadow:0 25px 60px #0007}}
    footer {{position:absolute;bottom:144px;width:100%;display:flex;align-items:center;justify-content:center;gap:27px;font:630 72px SF;letter-spacing:-.04em}}
    footer img {{width:145px;border-radius:32px}}
    .card img {{position:absolute}}
    </style><body>{trails()}{body}</body>'''


def render(size: str, tmp: Path) -> list[Path]:
    from playwright.sync_api import sync_playwright

    pw, ph = SIZES[size]
    zoom = pw / W
    H = ph / zoom
    html = tmp / f"panorama-{size}.html"
    html.write_text(layout(H, zoom))
    shot = tmp / f"panorama-{size}.png"
    with sync_playwright() as p:
        try:  # Playwright's bundled Chromium, else the installed Google Chrome
            browser = p.chromium.launch()
        except Exception:
            browser = p.chromium.launch(channel="chrome")
        page = browser.new_page(viewport={"width": pw * len(PANELS), "height": ph}, device_scale_factor=1)
        page.goto(html.as_uri())
        page.evaluate("document.fonts.ready")
        page.evaluate("""() => {
          for (const font of document.fonts) if (font.status !== "loaded") throw Error(font.family)
          for (const i of document.images) if (!i.naturalWidth) throw Error(i.src)
          for (const h of document.querySelectorAll("header")) {
            if (h.offsetWidth + h.offsetLeft > 1170) throw Error(h.innerText)
          }
        }""")
        page.wait_for_load_state("networkidle")
        page.screenshot(path=str(shot), full_page=False)
        browser.close()
    pano = Image.open(shot).convert("RGB")
    assert pano.size == (pw * len(PANELS), ph), pano.size
    out_dir = OUT / size
    out_dir.mkdir(parents=True, exist_ok=True)
    files = []
    for i, slug in enumerate(PANELS):
        tile = pano.crop((i * pw, 0, (i + 1) * pw, ph))
        f = out_dir / f"{slug}.png"
        tile.save(f, optimize=False)
        files.append(f)
    if size == "1206x2622":  # one panorama is enough for review
        pano.save(OUT / "panorama.png", optimize=False)
    shot.unlink()
    return files


def contact_sheet(files: list[Path], dest: Path) -> None:
    thumbs = [Image.open(f).convert("RGB") for f in files]
    tw = 402
    th = round(thumbs[0].height * tw / thumbs[0].width)
    gap, pad = 28, 60
    sheet = Image.new("RGB", (pad * 2 + len(thumbs) * tw + (len(thumbs) - 1) * gap, pad * 2 + th), "#E6E6E8")
    for i, t in enumerate(thumbs):
        sheet.paste(t.resize((tw, th), Image.LANCZOS), (pad + i * (tw + gap), pad))
    sheet.save(dest, optimize=False)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--size", choices=list(SIZES), action="append")
    ap.add_argument("--html-only", action="store_true")
    args = ap.parse_args()
    verify_sources()
    tmp = OUT / ".build"
    tmp.mkdir(parents=True, exist_ok=True)
    sizes = args.size or list(SIZES)
    if args.html_only:
        for s in sizes:
            pw, ph = SIZES[s]
            (tmp / f"panorama-{s}.html").write_text(layout(ph / (pw / W), pw / W))
        print(f"HTML in {tmp}")
        return
    for s in sizes:
        files = render(s, tmp)
        for f in files:
            im = Image.open(f)
            assert im.size == SIZES[s] and im.mode == "RGB", (f, im.size, im.mode)
        print(s, "->", ", ".join(f.name for f in files))
        if s == "1206x2622":
            contact_sheet(files, OUT / "contact-sheet.png")
    print("done")


if __name__ == "__main__":
    main()
