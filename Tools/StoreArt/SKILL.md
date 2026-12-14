---
name: prometheus-store-art
description: Rebuild and review Prometheus store panels from verified Sample Mode captures.
---

# Prometheus store art

Read the [capture record](../../docs/store/README.md) for device setup, compositions, panel order, sources and the release dependency.

1. Use a dedicated simulator with offline Sample Mode. Reproduce the actions in the capture record. Check the visible state after each launch. Wait for the tool row, approval sheet or picker to finish appearing before capturing.
2. Keep the native PNGs under `sources/`. Never redraw an interface, edit text inside a capture or substitute private content. For intended replacements, visually compare the old and new screen and confirm its dimensions. Run `shasum -a 256 Tools/StoreArt/sources/*.png` from the repository root and update only the reviewed entries in `sources.json`.
3. Use `python3 Tools/StoreArt/compose.py --html-only` to inspect the layouts. The coordinates inside a crop use source pixels. Layout positions use a 1206-pixel panel. Keep supporting art behind the captures and the label, action and proof in the same panel.
4. Run `python3 Tools/StoreArt/compose.py` for both native exports. Review the contact sheet, then each panel at half size and a 100% crop of each changed edge. Look for slivers of background, clipped words, incomplete menu choices, and seams in the panorama.
5. Check the listing against the intended build and run `python3 docs/app-store/scripts/check_listing.py`. Keep all outputs local.

Source hashes are exact. Chromium can round a few headline edge pixels differently across renders. In a repeat run on the same Mac, differences were confined to text antialiasing and never exceeded one RGB level per channel. Compare the rendered image before replacing a checked set.
