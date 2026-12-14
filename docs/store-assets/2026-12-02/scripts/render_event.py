#!/usr/bin/env python3
"""Render the In-App Event media for "Your agent, in 50 languages".

Outputs (next to this scripts/ folder):
  event-card.png     1920x1080, 16:9
  event-details.png  1080x1920, 9:16
  preview-contact-sheet.png

Visual language matches the approved header and search art in docs/app-store/:
ground #0d0c0c, the Firebringer figure blended with "lighten" and faded on its
left and bottom edges, an amber glow behind the flame, a soft ember bloom, a
graphite phone (#1c1c1e body, #3a3a3c ring, lead-blue halo) showing a real app
screenshot. No text in the art: Apple overlays the event badge and title at the
bottom left, so the lower third stays dark and calm.

The 50 languages nod is visual only: exactly 50 embers rise off the flame.

Deterministic: fixed seed, no clocks. Run:  python3 scripts/render_event.py
"""
from __future__ import annotations

import math
import os
import random

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.dirname(HERE)
REPO = os.path.abspath(os.path.join(OUT, "..", "..", ".."))
ICON = os.path.join(REPO, "App/Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png")
SHOTS = os.path.join(REPO, "docs/screenshots")

GROUND = (13, 12, 12)
EMBER = (219, 86, 43)
SPARK = (244, 178, 31)
LEAD = (95, 164, 185)
FLAME_IN_ICON = (0.835, 0.30)  # flame centre as a fraction of the icon art


def canvas(w, h):
    return np.full((h, w, 3), GROUND, dtype=np.float32)


def radial(img, cx, cy, r, color, alpha, falloff=0.72, sx=1.0):
    """Add a soft radial glow (closest-side gradient that reaches 0 at falloff*r)."""
    h, w, _ = img.shape
    y, x = np.ogrid[:h, :w]
    d = np.sqrt(((x - cx) / sx) ** 2 + (y - cy) ** 2) / (r * falloff)
    a = np.clip(1.0 - d, 0, 1) ** 1.6 * alpha
    col = np.array(color, dtype=np.float32)
    img[:] = img * (1 - a[..., None]) + col * a[..., None]


def place_figure(img, x, y, size, fade_left=0.22, fade_bottom=0.24, flame_glow=0.42):
    """Lighten-blend the icon art with the same edge masks as the header."""
    h, w, _ = img.shape
    # flame glow first (sits under the figure, like #flameglow)
    fx, fy = x + FLAME_IN_ICON[0] * size, y + FLAME_IN_ICON[1] * size
    radial(img, fx, fy, size * 0.68 / 2, SPARK, flame_glow)

    art = np.asarray(Image.open(ICON).convert("RGB").resize((size, size), Image.LANCZOS), dtype=np.float32)
    u = np.linspace(0, 1, size, dtype=np.float32)
    mx = np.clip(u / fade_left, 0, 1)  # transparent at left edge -> opaque at fade_left
    my = np.clip((1 - u) / fade_bottom, 0, 1)  # transparent at bottom edge
    mask = (my[:, None] * mx[None, :])[..., None]

    x0, y0 = max(x, 0), max(y, 0)
    x1, y1 = min(x + size, w), min(y + size, h)
    if x1 <= x0 or y1 <= y0:
        return
    sub = art[y0 - y:y1 - y, x0 - x:x1 - x]
    m = mask[y0 - y:y1 - y, x0 - x:x1 - x]
    region = img[y0:y1, x0:x1]
    lit = np.maximum(region, sub)
    img[y0:y1, x0:x1] = region * (1 - m) + lit * m
    return fx, fy


def rounded_mask(w, h, r, ss=4):
    m = Image.new("L", (w * ss, h * ss), 0)
    ImageDraw.Draw(m).rounded_rectangle([0, 0, w * ss - 1, h * ss - 1], radius=r * ss, fill=255)
    return m.resize((w, h), Image.LANCZOS)


def place_phone(img, x, y, width, shot, halo=0.18, lit=0.0):
    """Graphite phone with a real screenshot. Proportions follow the header phone
    (650 wide, 1412 tall, 100 radius, 15 bezel, 4 px #3a3a3c ring)."""
    k = width / 650.0
    W, H = int(round(650 * k)), int(round(1412 * k))
    R, B, ring = 100 * k, int(round(15 * k)), max(2, int(round(4 * k)))
    h, w, _ = img.shape

    # lead halo (box-shadow 0 0 120px rgba(95,164,185,.18))
    halo_img = Image.new("L", (w, h), 0)
    ImageDraw.Draw(halo_img).rounded_rectangle([x, y, x + W, y + H], radius=R, fill=255)
    halo_img = halo_img.filter(ImageFilter.GaussianBlur(120 * k * 0.5))
    ha = np.asarray(halo_img, dtype=np.float32)[..., None] / 255.0 * halo
    img[:] = img * (1 - ha) + np.array(LEAD, np.float32) * ha

    pw, ph = W + 2 * ring, H + 2 * ring
    body = Image.new("RGB", (pw, ph), (58, 58, 60))
    inner = Image.new("RGB", (W, H), (28, 28, 30))
    body.paste(inner, (ring, ring), rounded_mask(W, H, int(R)))

    sw, sh = W - 2 * B, H - 2 * B
    s = Image.open(os.path.join(SHOTS, shot)).convert("RGB")
    s = s.resize((sw, int(round(s.height * sw / s.width))), Image.LANCZOS).crop((0, 0, sw, sh))
    if lit > 0:
        sa = np.asarray(s, np.float32)
        tmp = canvas(sw, sh) * 0 + sa
        radial(tmp, sw / 2, sh / 2, min(sw, sh) / 2, SPARK, lit, falloff=1.0)
        s = Image.fromarray(np.clip(tmp, 0, 255).astype(np.uint8))
    body.paste(s, (ring + B, ring + B), rounded_mask(sw, sh, int(R - B)))

    pm = rounded_mask(pw, ph, int(R + ring))
    px, py = x - ring, y - ring
    # clip to canvas
    x0, y0 = max(px, 0), max(py, 0)
    x1, y1 = min(px + pw, w), min(py + ph, h)
    b = np.asarray(body, np.float32)[y0 - py:y1 - py, x0 - px:x1 - px]
    m = np.asarray(pm, np.float32)[y0 - py:y1 - py, x0 - px:x1 - px, None] / 255.0
    img[y0:y1, x0:x1] = img[y0:y1, x0:x1] * (1 - m) + b * m
    return x, y, W, H


def fade_bottom(img, start, end, strength=1.0):
    """Pull everything below `start` back toward the ground, fully by `end`."""
    h = img.shape[0]
    yy = np.arange(h, dtype=np.float32)
    t = np.clip((yy - start) / max(end - start, 1), 0, 1)
    t = (t * t * (3 - 2 * t)) * strength
    g = np.array(GROUND, np.float32)
    img[:] = img * (1 - t[:, None, None]) + g * t[:, None, None]


def embers(img, p0, p1, p2, n=50, seed=50, scale=1.0):
    """Exactly n embers along a quadratic arc from the flame, small and warm."""
    rng = random.Random(seed)
    h, w, _ = img.shape
    layer = np.zeros((h, w), np.float32)
    core = np.zeros((h, w), np.float32)
    yy, xx = np.ogrid[:h, :w]
    for i in range(n):
        t = (i + rng.random() * 0.8) / n
        bx = (1 - t) ** 2 * p0[0] + 2 * (1 - t) * t * p1[0] + t * t * p2[0]
        by = (1 - t) ** 2 * p0[1] + 2 * (1 - t) * t * p1[1] + t * t * p2[1]
        spread = (18 + 90 * t) * scale
        bx += rng.gauss(0, spread)
        by += rng.gauss(0, spread * 0.8)
        r = (1.2 + rng.random() * 3.2) * (1.15 - 0.6 * t) * scale
        bright = (0.55 + 0.45 * rng.random()) * (1.0 - 0.55 * t)
        x0, x1 = int(max(bx - r * 8, 0)), int(min(bx + r * 8 + 1, w))
        y0, y1 = int(max(by - r * 8, 0)), int(min(by + r * 8 + 1, h))
        if x1 <= x0 or y1 <= y0:
            continue
        d = np.sqrt((xx[:, x0:x1] - bx) ** 2 + (yy[y0:y1, :] - by) ** 2)
        layer[y0:y1, x0:x1] += np.exp(-(d / (r * 3.2)) ** 2) * bright * 0.55
        core[y0:y1, x0:x1] += np.clip(1.2 - d / r, 0, 1) * bright
    glow = np.clip(layer, 0, 1)[..., None]
    c = np.clip(core, 0, 1)[..., None]
    img[:] = img * (1 - glow) + np.array(SPARK, np.float32) * glow
    img[:] = img * (1 - c) + np.array((255, 236, 200), np.float32) * c


def grain(img, seed, amount=2.2):
    rng = np.random.default_rng(seed)
    img += rng.normal(0, amount, img.shape[:2])[..., None]


def save(img, name):
    out = Image.fromarray(np.clip(img + 0.5, 0, 255).astype(np.uint8), "RGB")
    out.save(os.path.join(OUT, name), optimize=True)
    return out


def event_card():
    W, H = 1920, 1080
    img = canvas(W, H)
    # ember bloom behind the figure, like #bloom
    radial(img, 760, 430, 900, EMBER, 0.16, sx=1.25)
    fx, fy = place_figure(img, 180, 70, 860)
    # phone at right, top third and middle; bottom bleeds and fades out
    place_phone(img, 1250, 150, 420, "thinking-line.png")
    embers(img, (fx, fy - 120), (fx + 140, 20), (1240, 170), n=50, seed=50, scale=1.0)
    fade_bottom(img, 500, 880, 0.98)
    grain(img, 1)
    return save(img, "event-card.png")


def event_details():
    W, H = 1080, 1920
    img = canvas(W, H)
    radial(img, 520, 620, 820, EMBER, 0.17, sx=1.0)
    fx, fy = place_figure(img, -300, 150, 1160)
    place_phone(img, 520, 760, 450, "thinking-line.png")
    embers(img, (fx, fy - 130), (fx - 120, 90), (330, 120), n=50, seed=51, scale=1.05)
    fade_bottom(img, 1150, 1520, 0.97)
    grain(img, 2)
    return save(img, "event-details.png")


def contact_sheet(card, details):
    pad, gap = 60, 60
    ch = 900
    cw = int(card.width * ch / card.height)  # 1600
    dh = ch
    dw = int(details.width * dh / details.height)
    sheet = Image.new("RGB", (pad * 2 + cw + gap + dw, pad * 2 + ch), (40, 40, 42))
    c = card.resize((cw, ch), Image.LANCZOS)
    d = details.resize((dw, dh), Image.LANCZOS)
    sheet.paste(c, (pad, pad))
    sheet.paste(d, (pad + cw + gap, pad))
    dr = ImageDraw.Draw(sheet)
    # mark the lower third Apple overlays (badge + title, bottom left)
    for (x, y, w, h) in ((pad, pad, cw, ch), (pad + cw + gap, pad, dw, dh)):
        ly = y + int(h * 2 / 3)
        for xx in range(x, x + w, 24):
            dr.line([(xx, ly), (min(xx + 12, x + w), ly)], fill=(120, 200, 220), width=3)
        dr.rectangle([x, y, x + w - 1, y + h - 1], outline=(90, 90, 92), width=2)
    sheet.save(os.path.join(OUT, "preview-contact-sheet.png"), optimize=True)


if __name__ == "__main__":
    card = event_card()
    details = event_details()
    contact_sheet(card, details)
    print("wrote event-card.png, event-details.png, preview-contact-sheet.png to", OUT)
