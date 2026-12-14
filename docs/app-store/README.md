# App Store playbook (iOS 27 era)

Researched 2026-12-02. Sources: Apple's live asset specs (pulled with `asc asset-library specs`, saved in
`source/apple-asset-specs-2026-12-02.json`), Apple developer news and help pages, and developer reports linked below.

## What's in this folder

| File | Placement | Spec |
|---|---|---|
| `prometheus-header-3840x1646.mp4` | Product page header video | 21:9, 3840x1646, 30 fps, 12 s seamless loop, H.264 High, BT.709, silent AAC track, faststart |
| `prometheus-header-3840x1646.png` | Header still / poster | 21:9 PNG, no alpha |
| `prometheus-search-2880x1920.mp4` | Search results video | 3:2, 2880x1920, same encode |
| `prometheus-search-2880x1920.png` | Search results still | 3:2 PNG, no alpha |

Story: Prometheus holds the fire, an ember arcs into the phone, and the phone cycles through a live reply, the approval
sheet and the chat list. All the screens are the real App Store screenshots. The headline reads "Your agent, in your pocket."

Source compositions are in `source/` (HyperFrames). To re-render: copy `01.png` to `04.png` and `icon.png` into
`source/<placement>/assets/`, then run `npx hyperframes@0.10.10 render --fps 30 --quality delivery`, then re-encode with
the ffmpeg line below.

```
ffmpeg -i in.mp4 -f lavfi -i anullsrc=r=48000:cl=stereo -shortest -map 0:v -map 1:a -c:v libx264 -profile:v high \
  -level:v 5.2 -pix_fmt yuv420p -r 30 -fps_mode cfr -crf 14 -preset slow -color_primaries bt709 -color_trc bt709 \
  -colorspace bt709 -c:a aac -b:a 128k -movflags +faststart out.mp4
```

## Safe areas (this is where people get burned)

- **Header, Apple's official art safe area:** 1646x661 at x:1097, y:493. This is very conservative.
- **Header, measured:** on an iPhone held upright, about 17.6% is cut off each side, leaving x 676 to 3164 at full
  height ([forum](https://developer.apple.com/forums/thread/850418)). On iPad you see the full width but only the middle
  ~70% of the height (about y 247 to 1399). The back and share buttons sit over the top corners on iPhone.
- **Search results:** max 2168x1030 at x:836, y:765 on a 3840x2560 canvas, so the middle ~56% of the width and ~40% of
  the height.
- Both banners keep the headline and the fire inside every crop. The phone and figure bleed out on purpose.

## Uploading (needs Zayd's go-ahead: this is outward-facing)

No new app version needed. Upload to Asset Library, then submit for review. Once approved, publish it to the live version.

```
asc asset-library videos upload --library-id 6838232599 --file prometheus-header-3840x1646.mp4
asc asset-library videos upload --library-id 6838232599 --file prometheus-search-2880x1920.mp4
asc review items add --item-type appAssetLibraryVideos ...   # batch both into ONE submission
asc review submissions-submit --id SUBMISSION_ID --confirm
```

Gotchas from developer reports:
- One or two non-version review submissions are allowed in flight per platform, so batch them.
- Asset review took about 57 h in one report.
- Placement fails while a Product Page Optimization test is running.
- Apple may pick its own poster frame at 5 s. Set the poster after processing, because it can't be changed after approval.
- The ASC crop preview is unreliable. Check on a real iOS 27 device.
- Guideline 2.3.14 (Oct 16, 2026): 4+ content only, no prices, URLs or ©, no claims you can't back up, no Apple badges,
  no other platforms' logos.

## Prometheus audit, 2026-12-02 (from `asc`)

| Item | State | Action |
|---|---|---|
| Header media | none | upload the files above |
| Search results media | none | upload the files above (if it's missing, Apple falls back to in-app events, then previews and screenshots) |
| App preview video | none (0 videos) | cut a 15 to 30 s portrait preview from the demo build |
| Accessibility Nutrition Labels | none declared | fill in with `asc accessibility create`; they count toward editorial review |
| In-app events | none | create one (for example "Approve from anywhere" or a feature launch) and attach it to the nomination |
| Custom product pages | none | make pages for keyword sets like "ssh agent", "ai agent remote" and "claude code mobile"; up to 70 allowed, each tied to organic keywords |
| App Store tags | none | Apple generates these and they're reviewable with `asc app-tags list` |
| Featuring nomination | "Prometheus launch" SUBMITTED | add an App Enhancements nomination for the next big build, at least 3 weeks ahead |
| iPhone Duo screenshots | **missing** (only the 6.9" set is uploaded) | **required April 2027**; adding them now earns an "optimized for iPhone Duo" badge |
| Age rating: Shared Location, Dating | already answered (both No) | done; Jan 12, 2027 deadline met |
| SDK floor | | build with the iOS 27 SDK and target iOS 15 or later by **April 2027** |
