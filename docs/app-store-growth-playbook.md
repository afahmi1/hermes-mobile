# App Store growth playbook (iOS 27 era)

Researched 2026-12-02. Sources: Apple newsroom (June 8, 2026), App Store Connect release notes (through
Nov 19, 2026), Apple creative asset specs as reported by ObjectGraph (Nov 6, 2026), developer reports on X,
and a live audit of app 6838232599 through `asc` 7.9.0.

## Where Prometheus stands today (live audit)

| Lever | State on 2026-12-02 |
| --- | --- |
| Live version | 1.0.2 ready for distribution; build 1.0.3 (84) uploaded |
| Featuring nomination | One, `APP_LAUNCH`, submitted 2026-11-28, publish start 2027-02-01, iPhone, en-US |
| Header / search results creative assets | None. Asset Library holds only the six approved screenshots |
| App preview video | None |
| In-App Events | None |
| Custom product pages | None |
| Product page optimization tests | None |
| Accessibility Nutrition Labels | No declarations |
| Phased release | Not configured |
| Localizations | en-US only |
| Keywords | 100 of 100 characters used |
| Platform features editors look for | No App Intents, widgets, Live Activities or controls in the app |

## The tweet: header and search results videos

Apple calls them Creative Assets. Shipped in App Store Connect on 2026-10-05.

| | Header | Search results |
| --- | --- | --- |
| Size | exactly 3840 x 1646 (21:9) | 3:2, 1920 x 1280 to 3840 x 2560 |
| Frame rate | 30 or 60 fps | 30 or 60 fps |
| Length | 5 to 30 s, loops | 5 to 30 s, loops |
| File | .mp4 / .m4v / .mov, up to 500 MB | same |
| Sound | muted, viewer can unmute | muted, cannot unmute |

- One asset per slot. Video replaces the image; its poster frame is the still.
- A 16:9 image can serve both slots at once. There is no universal video.
- Reviewed on its own, no new app version. One versionless submission per platform at a time, so send the
  header and search asset together.
- First app version is the exception: place assets on the version and submit them with it.
- Shows on iOS 27 / iPadOS 27 only. Works with custom product pages and product page optimization.
- Cropping: iPhone shows roughly the middle 64% of the width, iPad roughly the middle 70% of the height.
  Keep the subject in the overlap in every frame. The ASC preview is reported to be inaccurate; developers
  needed several attempts.
- Encoding that Apple accepted: H.264 High, yuv420p, BT.709, constant 30 fps, silent stereo AAC track,
  `-movflags +faststart`. Check with `ffmpeg -v error -xerror -hwaccel videotoolbox -i file.mp4 -f null -`
  before uploading.
- Content rules: no prices, URLs, other stores or unprovable claims.

Contrary evidence to weigh:

- One developer's product page optimization test (header still vs video) found little difference.
- One developer reported version updates not rolling out while a video asset was live, until they switched
  back to an image. Watch for this after the next release.
- Product page optimization needs roughly 500 first-time downloads during a test to detect a 20% change.
  Prometheus traffic is likely too small for a conclusive result, so treat the video as brand polish, not a
  proven install lever.

CLI path: `asc asset-library specs`, `asc asset-library videos upload --library-id 6838232599 --file ...`,
`asc review items add --item-type appAssetLibraryVideos`, then submit the review submission.

## Everything else new worth using

Ranked by expected value for Prometheus.

1. **Featuring nomination, strengthened.** Already filed. Apple wants two weeks minimum and up to three months
   of lead time. Attach an In-App Event and supplemental materials, and file separate nominations for real
   moments (new functionality, a major update). Nominations are scriptable (`asc nominations`); list by
   state one value at a time; after a 500, list before retrying because creation can succeed anyway.
2. **Adopt platform features editors reward.** Live Activities and the Dynamic Island for a running agent
   turn, an App Intent ("Ask Hermes"), a Control Center control and a status widget all fit the product
   exactly and give the nomination a story. They also add Siri and Spotlight discovery surfaces.
3. **In-App Events.** Event cards appear on the product page, in search results and in editorial picks, can
   be found by search, can be installed from directly by non-users, and people can opt in to a notification.
   Up to 10 live at once, each up to 31 days, promoted up to 14 days ahead, reviewed without a new version.
   Must be a genuine time-limited moment, not a price promo. Creative assets can be reused here from the
   Asset Library.
4. **Accessibility Nutrition Labels.** Empty today. The app already targets Dynamic Type, Dark Mode,
   contrast and labels. Declare only what is verified per feature (VoiceOver, Voice Control, Larger Text,
   Dark Interface, Sufficient Contrast, Differentiate Without Color, Reduced Motion). Accessibility is one
   of the factors Apple lists for featuring.
5. **Search ASO.**
   - Title is the strongest ranking field. "Fire from the Gods" ranks for nothing anyone searches. Consider
     a title that names the job (for example around "AI Agent Remote"), within trademark care for "Hermes".
   - Keywords are full at 100 characters. Words already in title or subtitle ("ai", "agent", "anywhere",
     "your", "own") need not repeat. Free slots could go to searched terms like "llm", "ssh", "mobile".
   - Add localizations. Extra locales that a storefront also indexes give more keyword space; verify which
     locales each storefront indexes before relying on it.
6. **Custom product pages** for keyword-specific landing pages and links from posts, with a header asset each.
7. **Phased release** for 1.0.3 and later, so a bad build reaches 1% on day one instead of everyone.
8. **Personalized Collections and App Notes** (US English since June 2026). No application path; driven by
   on-device usage and downloads. Retention and engagement are the levers.
9. **Apple Ads.** Search now has more than one paid slot per query (iOS / iPadOS 26.2+, since March 2026).
   Small budgets on exact-match terms like "hermes agent" are cheap brand defense.

Not applicable now (no paid features): promoted in-app purchases (must handle `PurchaseIntent` at launch and
need a 1024 x 1024 square-corner image each), group purchases, App Store Bundles and Suites, Retention
Messaging, grouped IAP submissions.

## Deadlines that will bite

| Date | Requirement |
| --- | --- |
| 2027-01-12 | Answer the new age rating descriptors (Shared Location, Dating and Relationships) for all apps |
| Early 2027 | No new On-Demand Resources uploads (not used here) |
| April 2027 | iPhone Duo screenshots required for every submission |
| April 2027 | Uploads must be built with the iOS 27 SDK |

## Executed 2026-12-02 (Prometheus, app 6838232599)

| Lever | What was done | Object IDs |
| --- | --- | --- |
| Editable version | 1.0.3 created with build 84, manual release, phased release on | version `8be08aed-8f55-47c1-96aa-2be7f2e4a401` |
| Metadata | Name "Prometheus: AI Agent Remote", subtitle "Hermes Agent chat on iPhone", new keywords, entity-statement description, What's New | app info `6b3577b3-52cc-4bb1-a4bb-78f717166a8a` |
| Promo text | New promo text on live 1.0.2 and on 1.0.3 | |
| Localization | 50 locales on 1.0.3 (name, subtitle, keywords, description, promo, What's New). Source of truth: `docs/app-store/metadata/`, applied with `docs/app-store/scripts/apply_all.py` | |
| US keyword spread | The 9 US-indexed locales carry unique English terms (no repeats of en-US), about 80 extra US terms. `docs/app-store/scripts/us_spread.py` | |
| Creative assets | Header (3840x1646) and search (2880x1920) videos uploaded and submitted together, poster frame 00:00:00:15 | videos `d9000019-7972-8617-8131-7196431c1757`, `c6800019-7972-8617-8114-1c2c3d9f872b`; review submission `35b44b7c-1e04-4daf-923b-e435ba64793e` (WAITING_FOR_REVIEW) |
| Featuring nominations | "Prometheus in 50 languages" (APP_ENHANCEMENTS, from 2026-12-17) with event attached, 50 locales, repo as supplemental. "Your AI agent on the Lock Screen" (APP_ENHANCEMENTS, from 2027-01-19). Existing APP_LAUNCH kept | `0bc82434-2f73-4ddd-87ce-7dc5038ed11f`, `a275cd3b-3528-4689-9f05-e6c78c33bd48`, `595d69c6...` |
| In-app event | MAJOR_UPDATE "Your agent, in 50 languages", 2026-12-17 to 2027-01-16, 16 locales, card and details art on every locale. DRAFT, not submitted | event `6842092616` |
| Accessibility label | iPhone declaration DRAFT (VoiceOver, Voice Control, Larger Text, Dark Interface, Differentiate Without Color, Sufficient Contrast, Reduced Motion) | `fc083806-329f-4712-a75a-db27ea5c875b` |
| Custom product pages | "Self-hosted agent", "Coding agent on iPhone", "Approve agent actions", each with its own promo text. Assign keywords after 1.0.3 is approved | `93748e4a-...`, `42d84805-...`, `553fd78a-...` |
| Analytics | ONGOING report request (data in 1 to 2 days) | `67798f9c-5870-4906-8dd2-e94b0a8fbf2d` |
| Apple Ads | "Prometheus US Brand Exact": US, Search Results, $1/day, Dec 2 to Dec 7 (about $5 total), Search Match off, 9 exact keywords, $0.80 max CPT. Status "App pending" at creation | Ads org 25467540 |
| AEO drafts | `docs/app-store/aeo/` (llms.txt, JSON-LD, README and repo edits). Not published | |

### Claims staged but not yet true (make true before submitting or publishing)

1. "Prometheus now speaks 50 languages" (event 6842092616 and nomination 0bc82434): the store listing is in 50
   languages, but the app UI is English only (no String Catalog). Add `Localizable.xcstrings` and translate it into
   the same 50 locales, or reword the event to "Now on the App Store in 50 languages" before submitting it.
2. Lock Screen nomination a275cd3b: Live Activities, Siri / App Intents, a widget and a Control Center control are not built.
3. Accessibility declaration fc083806: verify each feature on a device before publishing.

### Learned today

- The keyword limit is 100 characters, not bytes: ASC stored a 240-byte Hindi keyword string intact.
- `asc localizations create --if-exists update --keywords ...` changes only the keywords.
- In-app event media is stored per localization: upload the art to every event locale.
- Apple Ads API access needs a separately invited API user (a second Apple ID), so `asc ads` cannot be authorized
  from the existing login alone. The web UI works from the signed-in chrome-debug profile.
- The Apple Ads web UI is built from web components: query inputs through shadow roots and click with real mouse events.
- Apple Ads IDs: Prometheus US Brand Exact = campaign 2145258249. Zone US Brand Exact = campaign 2145258103 (ad group 2153343178), created for the Zone thread: $1/day, Dec 2 to Dec 7 11:59 PM PT, 6 exact "zone ..." keywords, $1.00 max CPT. Apple rejects a max CPT above the daily budget, so a $1/day campaign caps bids at $1.00.
