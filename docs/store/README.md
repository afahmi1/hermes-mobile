# Prometheus store screenshots

[6.9 inch, 1320 × 2868](1320x2868) · [1206 × 2622](1206x2622) · [Continuous panorama](panorama.png) · [Source hashes](../../Tools/StoreArt/sources.json)

![Six English panels showing the chat list, a running reply, a command approval, Status, model selection and attachments](contact-sheet.png)

The [bookmark](https://x.com/BusDownBonnor/status/2132199409089991101) points to [Screenshot First’s reel](https://x.com/screenshotfirst/status/2131328142904057880). The closest set was the black workout tracker near 9.7 seconds, identifiable by the calendar and the workout log. Both apps have dense lists and live numbers. Its short, left-aligned headlines highlight one action in color. Alternating phones rise from the bottom or hang from the top, putting the useful part of each screen closest to the caption.

Here SF Pro carries the action and SF Mono names the feature, following [Thermocline](../../DESIGN.md). Wing blue picks out the verbs, amber dots mark the labels and a sweep of terracotta lines carries the Firebringer’s gesture across the seams. The two paper close-ups isolate decisions. All artwork comes from the app icon and original CSS and SVG. No reel assets are included.

## Capture record

December 14, 2026. HermesMobile Debug, version 1.1.0 build 91, source revision `6ee6687`. One dedicated iPhone 18 Pro Max simulator on iOS 27.2, English, native 1320 × 2868. The Debug shortcut enters the same offline fixtures as Explore a Sample. No personal chats or live commands. Sample results, provider and model names, and timings are part of the app UI. The simulator status bar uses 9:41. Raw PNGs are [here](../../Tools/StoreArt/sources).

| Panel | Capture | Shot |
| --- | --- | --- |
| 01 Hermes Agent in your pocket. | chats-dark.png | Chats with a pinned thread, under the Firebringer icon |
| 02 Watch each step unfold. | steps.png | Running reply with command details expanded |
| 03 Allow it once. Or say no. | approval-light.png | Approval sheet for the sample push |
| 04 See what’s running. | status-dark.png | Status summary and running jobs |
| 05 Pick a model for each chat. | picker.png | Model & Effort with Model expanded and scrolled down |
| 06 Send a file. Scan a page. | plus.png | Native attachment menu |

Build the project per [the contributor guide](../../README.md#contributing). Use a new simulator, its own UDID and the signed app’s bundle ID. Run each shot separately with `xcrun simctl launch --terminate-running-process "$UDID" "$BUNDLE" -HMDemo 1 -HMNoWhatsNew 1` and the arguments below. Switch appearance with `xcrun simctl ui "$UDID" appearance dark` or `light`. Wait for content to settle before `xcrun simctl io "$UDID" screenshot shot.png`.

- Use `-HMTab 0` for Chats and `-HMTab 3` for Status.
- For the other four shots add `-HMTab 0 -HMOpenChat default/demo-thermocline`. For the live reply add `-HMDemoLive 1` and expand the running command. For approval use `-HMDemoLive 1 -HMDemoApproval 1` in Light.
- For model selection add `-HMOpenRuntime 1`, expand Model and scroll to the choices. For attachments tap the composer’s plus in Light.

## Rebuild and check

From the repo root on macOS with SFNS and SFNSMono installed, run the following in a Python environment. The renderer adapts Plumb’s StoreArt workflow and can also use installed Chrome.

```sh
python3 -m pip install Pillow playwright
python3 -m playwright install chromium
python3 Tools/StoreArt/compose.py
```

Use `--html-only` for local layouts or `--size 1320x2868` for just the larger set. The smaller render also produces the panorama and contact sheet. The script checks SHA-256 before rendering, checks the fonts and headline bounds, and checks exported sizes and RGB mode. New captures have different timestamps. Review them before replacing pins.

Chromium renders both sizes directly. Only the attachment menu crop is enlarged, approximately 1.41× and 1.54× respectively in the smaller and larger sets. The icon reaches 1.09× in the larger set. Captures are cropped, scaled and framed only. Compare with the release build if the interface changes. These are local English assets.

## Listing compatibility

The [English listing](../app-store/metadata/en-US.json) and [translations](../app-store/metadata/locales) describe the provider permission sheet. Use them only with a build that includes the named-provider permission check before sending chat content. The pictured build’s general sign-in consent alone does not support that claim. In a release candidate, check that a new provider is identified, denying permission prevents sending, and an approved provider is remembered. Sample Mode has separate consent and sends nothing.

Run `python3 docs/app-store/scripts/check_listing.py` to check the local fields and keyword formatting. Review translated wording and any product names separately. The historical keyword spread script rewrites localized terms, so rerun checks if those fields change.
