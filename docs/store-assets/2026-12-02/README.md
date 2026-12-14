# In-App Event media: "Your agent, in 50 languages" (2026-12-02)

Event media for the Prometheus In-App Event about the listing now speaking 50 languages. The header and search
assets are not here: the approved ones live in `docs/app-store/` and this art matches their look.

| File | Size | Use |
|---|---|---|
| `event-card.png` | 1920 x 1080, 16:9, RGB, no alpha | Event card (Today, search, product page) |
| `event-details.png` | 1080 x 1920, 9:16, RGB, no alpha | Event details page |
| `preview-contact-sheet.png` | 2286 x 1020 | Review sheet: both images, dashed line marks the lower third |
| `scripts/render_event.py` | | Generator for all three files |

## Design

- Same visual language as the approved header and search art: ground `#0d0c0c`, the Firebringer figure from the app
  icon blended with lighten and faded at its left and bottom edges, an amber glow behind the flame, a soft ember
  bloom, and a graphite phone (`#1c1c1e` body, `#3a3a3c` ring, lead-blue halo) with the same proportions as the
  header phone.
- The phone shows a real app screen, `docs/screenshots/thinking-line.png` (a live transcript with a running command).
  The screen is unedited; only its bottom fades into the dark.
- The 50 languages idea is shown, not written: exactly 50 embers rise off the flame.
- No text, no title, no prices, no URLs. Apple overlays the event badge and title at the bottom left, so everything
  below two thirds of the height fades back to the ground. Measured mean brightness of the lower third is 13.2
  (card) and 12.9 (details) on a 0 to 255 scale, against a ground of about 12.
- The screenshot is English. The art does not claim the app interface itself is translated, only the event theme.

## Re-render

```
cd "docs/store-assets/2026-12-02"
python3 scripts/render_event.py
```

Needs Python 3 with Pillow and NumPy (tested with Pillow 12.2.0 and NumPy 2.4.1). Inputs: the app icon at
`App/Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png` and `docs/screenshots/thinking-line.png`. The output
is deterministic (fixed seeds); two runs gave identical files.

## Verification

```
event-card.png             (1920, 1080) RGB  lower-third mean 13.2  sha256 e11d6c86d638887d...
event-details.png          (1080, 1920) RGB  lower-third mean 12.9  sha256 ca825b9927c32681...
preview-contact-sheet.png  (2286, 1020) RGB
```

Nothing was uploaded to App Store Connect. Attaching these to an event is a separate, outward-facing step.
