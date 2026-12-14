# App Store growth levers for a tiny indie (December 2026)

Researched 2026-12-02 for two apps: **Prometheus** (app 6838232599, iPhone remote for Hermes Agent, free, en-US only)
and **Zone** (app 6830955448, AI voice-to-text dictation, en-US only). This extends
`docs/app-store-growth-playbook.md` (Creative Assets, featuring nomination, In-App Events and deadlines are covered
there and not repeated here). Traffic is tiny, so nothing below depends on A/B significance.

Sources: Apple developer docs and newsroom (live fetches today), App Store Connect via `asc` 7.9.0 (read-only),
DataForSEO App Store data via Monid (6 calls, about $0.06), X via `bird` (17 read-only searches), Reddit
(r/iOSProgramming, r/AppStoreOptimization, r/ASO, r/SideProject, r/iosdev), arXiv / PubMed research index.
Nothing was posted, sent or changed in App Store Connect.

## What the live data says about our two apps (2026-12-02)

| Check | Prometheus | Zone |
| --- | --- | --- |
| Name / subtitle | "Prometheus: Fire from the Gods" / "Your own AI agent, anywhere" | "Zone: AI Voice to Text Dictate" / "Meeting Recorder & Transcripts" |
| Age rating | (not checked) | 4+ |
| Keywords (en-US) | 100/100 chars: hermes, remote, client, chat, coding, assistant, automation, self-hosted, terminal, ... | 99/100: dictation, transcribe, transcription, speech, audio, sound, talk, notes, taker, record, ... |
| Categories | Productivity / Developer Tools | Productivity / Utilities |
| Localizations | en-US only (so 9 extra US-indexed keyword sets unused) | en-US only |
| Apple app tags | none returned by the API | none returned by the API |
| US rank, "hermes agent" | not in top 100 (209 results). At least 10 Hermes clients rank: Hermex #2, Hermes Conduit #3, Hermes Paper #7, ERMIS #8, Companion for Hermes Agent #19, AgentHub #20, Hermit #26 ... | n/a |
| US rank, "ai agent remote" | not in top 100. Top 5 all use the exact phrase in the name ("Nexting: AI Agent Remote", "Klee - AI Agent Remote", ...) | n/a |
| US rank, "dictation" | n/a | #95 of 249 |
| US rank, "voice to text" | n/a | not in top 100 |

Keyword volumes (DataForSEO App Store estimates, US, monthly):

- Dictation space (from Wispr Flow's ranked set): "voice to text" 3,450 (plus "voice.to text" 4,048), "dictation" 926,
  "typeless" 397, "dictation app" 240, "voice typing" 217, "voice dictation" 127, "voice input" 68, "ai keyboard" 67,
  "speech to text ai" 52, "ai voice to text" 37, "iphone dictation" 26, "dictation app free" 22.
- Hermes space (from Hermes Conduit's ranked set): "hermes app" 30 (polluted by the parcel company), "hermes client" 10,
  "hermes iphone" 8, "hermes mobile" 8, "hermes chat" 8, "hermes agent mobile app" 7. Store search demand for this niche
  is tiny. For Prometheus, App Store search is a conversion surface, not a discovery engine; discovery has to come from
  GitHub, the Hermes community, Reddit/X and answer engines.

What it means: for Prometheus the biggest lever is the **name field** (every app outranking it has the searched phrase in
its name, and "Fire from the Gods" matches nothing anyone types). Zone already has "Voice to Text" whole in its name and
still sits outside the top 100 for that phrase with 3 ratings, so for Zone the binding constraint is **ratings and
download velocity**, plus aiming at less contested phrases ("dictation", "voice typing", "dictation app") where #95 can
move with a few installs. For both, the next lever is **filling the 9 extra US-indexed locales** (see Q1).

## Ranked levers (impact per effort, tiny indie)

Effort: S = under 1 hour, M = an afternoon, L = days / needs a build. Risk is review or downside risk.

| # | Lever | What to do | Effort | Evidence / source | Risk |
| --- | --- | --- | --- | --- | --- |
| 1 | Put the searched phrase in the app name | Zone: keep "Voice to Text" and change "Dictate" to "Dictation" (the 926/month noun people type), e.g. "Zone: Voice to Text Dictation". Prometheus: brand plus job, e.g. "Prometheus: AI Agent Remote" (the exact phrase the top 5 for "ai agent remote" use). Rewrite only with a new version; titles index on release. | S | Apple: title, subtitle, keywords, category are the text-relevance fields ([search](https://developer.apple.com/app-store/search/)); X @vovalukashov: "#2 for 'manual j' with 1 rating" when phrase is whole in name, #75 when split name/subtitle ([x.com/i/status/2116880073080893842](https://x.com/i/status/2116880073080893842)); Monid ranks above | Low. Avoid other developers' product names in the name (4.1(c)) |
| 2 | Fill the 9 extra US-indexed localizations | Add name, subtitle, 100-char keywords for Spanish (Mexico), Portuguese (Brazil), French, Chinese S/T, Korean, Russian, Arabic, Vietnamese. That is up to 900 extra keyword characters for the US alone. Write real translations in the description; use keyword fields for distinct English and native terms. | M | Apple table ([localizations](https://developer.apple.com/help/app-store-connect/reference/app-information/app-store-localizations)); X @mstdayoub "downloads nearly doubled" ([status/1771235558162907549](https://x.com/i/status/1771235558162907549)); many Reddit threads, see Q1 | Medium if a locale is pure English keyword stuffing (2.3.7), see Q1 gotchas |
| 3 | Rewrite the subtitle as a second keyword cluster | Not a tagline. Prometheus: "Remote for Hermes Agent" style phrase; Zone: "Dictate, transcribe, AI keyboard". Do not repeat words already in name or keywords. | S | Apple search doc; X @Jinlikethedrink ("subtitle usually a second keyword cluster") ([status/2126296743159431678](https://x.com/i/status/2126296743159431678)) | Low |
| 4 | Clean the keyword field | Remove words already in name/subtitle/category, plurals, "app". Zone: add "voice typing", "typeless"-style intent words only if not competitor names; add "keyboard", "wispr" is a competitor name (do not). Prometheus: add "ssh", "tailscale"(trademark, see risks), "llm", "mobile". | S | Apple search doc (duplicates, plurals, generic, competitor names) | Low; competitor names = rejection |
| 5 | Ask for ratings at the success moment | `RequestReviewAction` after the 2nd or 3rd successful dictation / agent reply, never after an error or a permission prompt. Up to 3 prompts per 365 days per user. | S | [Apple ratings page](https://developer.apple.com/app-store/ratings-and-reviews/); X @Jinlikethedrink ([status/2128124276343537933](https://x.com/i/status/2128124276343537933)); research: ratings and review counts correlate with installs ([Huang & Bashir 2017](https://doi.org/10.2196/mhealth.6827)) | Low. Custom pre-prompt gating is the risk |
| 6 | Reply to every review, lowest first | Short, specific, mention the fix version. Reviewer is notified and can update the rating. | S | Apple ratings page; research: replying raises chance a user updates rating up to 6x (Hassan et al., cited in [arXiv 2002.03552](https://arxiv.org/abs/2002.03552)) | None |
| 7 | Custom product pages with assigned keywords | One CPP per intent ("dictation keyboard", "meeting transcription", "hermes agent remote"). Assign keywords (must already be in the latest approved version's keyword list). Screenshot 1 repeats the phrase. | M | [Apple CPP](https://developer.apple.com/app-store/custom-product-pages/), [ASC help](https://developer.apple.com/help/app-store-connect/create-custom-product-pages/configure-multiple-product-page-versions); see Q2 | Low; keywords drop off when a new CPP version is approved (see Q2) |
| 8 | AEO: write the answer you want quoted | One page per question on the website and GitHub README: "Best iPhone app for Hermes Agent", "Wispr Flow alternative for iPhone", "How to dictate into any app on iPhone". First line states the answer with the app name; a dated comparison table. Ask new users "How did you find us?" | M | X @chddaniel on Tally: 43% of new users from ChatGPT/Claude/Gemini, ranked listicle and alternative pages ([status/2121249731955560697](https://x.com/i/status/2121249731955560697)); arXiv 2606.20065: ranked "best-of" listicles are about 21% of AI citations, niche brands appear in only 11% of answers | Low. Do not make unverifiable claims |
| 9 | GitHub README and community presence (Prometheus) | Hermes users live on GitHub, Discord, X, Reddit. README with App Store badge, screenshots, "works with Hermes Agent" line, link to a campaign-tokened App Store URL. Get listed in the Hermes Agent docs or awesome lists. | S | arXiv 2509.08919: AI search over-weights earned (third-party) media; Monid: store demand for Hermes terms is under 50/month | None |
| 10 | Smart App Banner + campaign links on zayd.wtf / wtf.zayd.zone | `<meta name="apple-itunes-app" content="app-id=...">`; every external link carries `pt` and `ct` so App Analytics shows which post drove installs (shows after 5 first-time downloads and 24 hours). | S | [Campaign links](https://developer.apple.com/help/app-store-connect-analytics/acquisition/campaign-links/), [Smart App Banners](https://developer.apple.com/documentation/webkit/promoting-apps-with-smart-app-banners) | None |
| 11 | Siri AI / App Intents (Developer Preview, iOS 27.3 beta) | Expose "Ask my agent" (Prometheus) and "Start dictation / Transcribe file" (Zone) as App Intents and App Shortcuts; donate entities to the Spotlight semantic index. Siri AI can now surface any Spotlight entity and run custom actions. Also feeds featuring story. | L | [Apple news, Nov 3 2026](https://developer.apple.com/news/?id=gdk2umrf) | Low; preview APIs can change |
| 12 | Mac and Vision Pro availability | Confirm "iPhone and iPad Apps on Apple Silicon Mac" is on. Both apps make sense on a Mac (Zone especially). Mac App Store search is a separate, less crowded index. | S | [Mac availability](https://developer.apple.com/help/app-store-connect/manage-your-apps-availability/manage-availability-of-iphone-and-ipad-apps-on-macs-with-apple-silicon/), [Vision Pro](https://developer.apple.com/help/app-store-connect/manage-your-apps-availability/manage-availability-of-iphone-and-ipad-apps-on-apple-vision-pro/); X @szamski: Mac impressions up 3,000% after a keyword rewrite ([status/2122336389861876070](https://x.com/i/status/2122336389861876070)) | Medium: a broken Mac experience earns 1-star reviews; test first |
| 13 | Promotional text as a live headline | 170 chars, changes without review, not indexed. Use for the current hook ("Now with ..."), seasonal angle, or review-week messaging. | S | Apple search doc ("doesn't affect search ranking"); X @Jinlikethedrink ([status/2124193374903095354](https://x.com/i/status/2124193374903095354)) | None |
| 14 | Screenshot 1 caption = the search phrase | In search results the first 1 to 3 screenshots show beside the rating. Caption states the outcome in the searched words. | M | Apple search doc; X @Jinlikethedrink ([status/2126296743159431678](https://x.com/i/status/2126296743159431678)) | Low (2.3.3: screenshots must show the app in use) |
| 15 | Description written for LLM app tags and answer engines | Description is not a keyword field on iOS, but Apple's LLM-generated app tags are built from your metadata (US, en-US only), and answer engines read the web listing. State concrete jobs and who it is for in plain sentences. | S | Apple search doc ("tags generated using LLMs based on the metadata you've provided"); [ASC app tags](https://developer.apple.com/help/app-store-connect/manage-app-information/manage-app-tags); `asc app-tags list` returned none for both apps today | Low |
| 16 | Apple Ads, tiny budget | Exact-match brand campaign plus 10 to 20 category terms; one low-bid Search Match discovery group with all exact terms as negatives. Point ad groups at matching CPPs. Consider Mexico or other cheaper storefronts first. | S | X @kemalbuilds: exact keyword 0.45/install vs Search Match 1.05 eating 75% of a 2 euro/day budget ([status/2120083429240803815](https://x.com/i/status/2120083429240803815)); @victorinpublic: US got 0 impressions at 1.20/tap, Mexico 0.33/install ([status/2112883921377518042](https://x.com/i/status/2112883921377518042)); [Apple Ads compare](https://ads.apple.com/app-store/help/apple-ads-basic/0001-compare-apple-ads-solutions) | Money only; brand terms look best but may be installs you would get anyway |
| 17 | Category choice | Zone (Productivity / Utilities) is right. Prometheus (Productivity / Developer Tools): consider swapping to Developer Tools primary, a much smaller chart where a few downloads can chart, and the honest home for a self-hosted agent client. | S | Apple: primary and secondary categories are indexed; irrelevant categories are a rejection ground ([search](https://developer.apple.com/app-store/search/)) | Low |
| 18 | Featuring odds: accessibility, localization, platform tech | Apple lists accessibility, localization and new technologies among what editors look for. Accessibility Nutrition Labels, real localizations and App Intents / Live Activities each strengthen a nomination. | M to L | [Getting featured](https://developer.apple.com/app-store/getting-featured/) | None |
| 19 | Ratings reset only when it helps | Reset summary rating with a version only if old ratings reflect a fixed problem. Both apps have very few ratings, so do not reset. | S | [Reset overview rating](https://developer.apple.com/help/app-store-connect/monitor-ratings-and-reviews/reset-an-app-overview-rating/) | Irreversible; few ratings deter installs |
| 20 | What's New text | Write it for humans and reviewers who see it; reply-to-review with the fix version. Not indexed. | S | Apple ratings page (mention fixes in release notes) | None |
| 21 | Privacy label and third-party AI disclosure | Zone sends audio to an AI service? State it in-app with consent (5.1.2(i), Nov 2025) and keep the nutrition label accurate. A clean "Data Not Collected" label is a conversion signal for Prometheus (self-hosted). | S | [Guidelines update Nov 13 2025](https://developer.apple.com/news/?id=ey6d8onl) | High if undisclosed AI sharing |
| 22 | Universal links and CPP deep links | Make shared links open the app; give each CPP a deep link to the matching screen (iOS 18+). | M | [Apple CPP](https://developer.apple.com/app-store/custom-product-pages/) | Low |
| 23 | Localize beyond the US | Each other storefront has its own keyword field; translated pages matter for featuring (regionally curated). Germany, Japan, Brazil, Mexico are natural for dictation. | M | X @apptierlist: 60.5% of US top-10 results also top 10 in Germany, 18% absent ([status/2128086502261326040](https://x.com/i/status/2128086502261326040)); @PopCata350599: 37% of top apps show English pages in DE and FR | Low |
| 24 | Pre-orders for new apps | For the next app, a pre-order period lets a launch nomination and CPPs go live before day one. | S | [Getting featured](https://developer.apple.com/app-store/getting-featured/) | None |
| 25 | iPad support | Universal app widens the iPad search index and featuring surfaces; Prometheus and Zone both fit iPad. | L | Apple search doc (results differ by platform) | Low, but iPad screenshots and QA required |

Lower value for us right now: App Clips (needs a code-path and only helps local/instant use cases), icon A/B tests
(traffic too low), Apple Design Award (long shot, but entering costs nothing if the app is exceptional), price and
territory games (both apps are free; keep "available in new territories" on, which it is).

## Q1. Which localizations does each storefront index, and the extra-locale trick

Apple's current table ([App Store localizations](https://developer.apple.com/help/app-store-connect/reference/app-information/app-store-localizations), fetched 2026-12-02)
lists for **United States**: default **English (US)**; additional supported languages **Arabic, Chinese (Simplified),
Chinese (Traditional), French, Korean, Portuguese (Brazil), Russian, Spanish (Mexico), Vietnamese**.

Other storefronts worth knowing:

| Storefront | Default | Additional |
| --- | --- | --- |
| United Kingdom | English (U.K.) | none |
| Canada | English (Canada) | French (Canada) |
| Australia | English (Australia) | English (U.K.) |
| Germany, France, Italy, Spain, Netherlands, Sweden | their language | English (U.K.) (Spain also Catalan) |
| Japan | Japanese | **English (US)** (so en-US metadata is indexed in Japan) |
| Switzerland | German | English (U.K.), French, Italian |
| India | English (U.K.) | Bangla, Gujarati, Hindi, Kannada, Malayalam, Marathi, Odia, Punjabi, Tamil, Telugu, Urdu |
| Mexico and most of Latin America | Spanish (Mexico) | English (U.K.) |
| Brazil | Portuguese (Brazil) | English (U.K.) |
| Most other countries | English (U.K.) | varies |

Important nuance: Apple's page frames these as the languages a customer may be shown, not as an explicit "indexing"
list. Practitioners consistently report that keywords from the additional locales are indexed in that storefront
(X @onmyway133, @kedytcom, @DevaiahShrithan, @mstdayoub; Reddit r/iOSProgramming and r/AppStoreOptimization threads
in the sources list). Treat it as strongly supported but unofficial, and verify with a rank check after release.

The trick: for the US storefront, fill the name, subtitle and keyword fields of the 9 extra locales. That is up to
10 x 100 keyword characters plus extra names and subtitles that can carry more phrases. Two side effects to note:

- **English (U.K.) is the second language in most countries** (and the only one in the UK, Ireland, India default).
  An en-GB localization is therefore a second keyword set for a large part of the world, not just the UK.
- **Japan indexes English (US)**, so en-US keywords already work there.

Gotchas:

- People whose device language is one of those locales will see that page. A Spanish (Mexico) page filled with
  English keyword strings but no Spanish description looks broken to them. Translate the visible text.
- Duplicate words across locales do not add anything in the same storefront; use each locale for new terms.
- Keyword stuffing and irrelevant terms are a 2.3.7 rejection risk in any locale. Competitor names are banned in all of
  them.
- Ranking strength from a secondary locale is reported as weaker than the same word in the primary title.
- A new localization adds screenshots and review surface you must keep current on every release.

## Q2. Can custom product pages be assigned keywords for organic search?

Yes. Apple: "You can also assign keywords to your custom product page ... This lets your custom product page appear in
search results for those selected keywords, rather than your default product page"
([Apple CPP](https://developer.apple.com/app-store/custom-product-pages/)).

How (ASC help, [configure multiple product page versions](https://developer.apple.com/help/app-store-connect/create-custom-product-pages/configure-multiple-product-page-versions)):
Apps > app > Custom Product Pages > choose page > Keywords section > select keywords per localization > Publish.

Limits and rules:

- Keywords can only be chosen **from the keywords of your latest approved app version**. A CPP does not add new
  ranking terms; it changes which page a searcher sees for terms you already rank for. So add the terms to the main
  keyword field (or extra locales) first, ship that version, then assign them to CPPs.
- Up to **70** custom product pages per app.
- Each keyword combination should map to one page; select a unique set per page.
- The page is searchable only after it is approved and set to visible. CPPs are reviewed separately from app versions.
- Keywords can be disabled individually.
- Deep link per CPP (iOS 18 and later).
- Analytics per page in App Analytics (impressions, downloads, conversion, retention). Apple's average: +2.5 points
  conversion versus the 1.6% default page average.
- Gotcha from practice: when Apple approves a **new version** of a CPP, its search keywords can come back empty; check and
  re-add after every CPP edit (X @RummenigeBV, [status/2125299117098168639](https://x.com/i/status/2125299117098168639)).
- Header and search-result Creative Assets work per CPP, so a CPP can show a header that matches the query.

## Q3. Ratings and reviews

- **Timing.** Apple: ask "when users are most likely to feel satisfaction ... completed an action, level, or task", and
  do not interrupt. The system shows the prompt at most three times per 365 days per user and may not show it at all
  ([Apple](https://developer.apple.com/app-store/ratings-and-reviews/)). Practitioners: after the second or third success,
  never after a paywall, an error or a permission prompt (X @Jinlikethedrink). For Zone: after a dictation is pasted
  successfully for the 3rd time. For Prometheus: after an agent reply completes in a session that connected first try.
- **Call it from code paths, not a "Rate us" button.** A button should open the write-review URL
  (`https://apps.apple.com/app/id<ID>?action=write-review`) instead.
- **No gating.** Do not show a custom "Do you like the app?" screen and send only happy users to the prompt. Custom review
  prompts are disallowed (guideline 5.6.1) and review gating is the most-cited mistake (X @jyriso).
- **Reply.** You can reply to any review; the reviewer is notified and can update it. Prioritize low ratings and bug
  reports, keep replies short and specific, and point fixes to the version number. Research: replying raises the chance
  a user updates a rating by up to six times (Hassan et al., summarized in [arXiv 2002.03552](https://arxiv.org/abs/2002.03552)).
- **Reset.** Summary rating can be reset when a version is released; it applies to all regions, written reviews stay,
  and it cannot be undone ([ASC help](https://developer.apple.com/help/app-store-connect/monitor-ratings-and-reviews/reset-an-app-overview-rating/)).
  With a handful of ratings, never reset: Apple itself warns that few ratings may discourage downloads.
- **Why it matters for rank.** Apple names ratings and reviews as ranking inputs and shows them in search results.
  Research across store categories finds ratings and review counts correlate with installs
  ([Huang & Bashir 2017](https://doi.org/10.2196/mhealth.6827), [Pereira-Azevedo 2016](https://doi.org/10.2196/mhealth.5738)).
  When apps sit close together, rating volume tends to matter more than a perfect average (X @Jinlikethedrink).

## Q4. Every other lever, with notes

**Metadata fields**

- *Name (30 chars):* strongest field. Put the exact searched phrase in it whole. Renames only take effect with a version.
- *Subtitle (30 chars):* second keyword cluster. Indexed.
- *Keywords (100 chars):* commas, no spaces after commas; no repeats of name/subtitle/category words, no plurals of
  existing words, no "app" (Apple search doc).
- *Promotional text (170 chars):* not indexed, no review needed. Use for current hooks.
- *What's New:* not indexed; a trust and reviewer-communication surface.
- *Description:* not a keyword field on iOS, but it feeds Apple's LLM app tags (US) and is what answer engines and
  Google read. Write plain sentences about jobs and audiences; a short FAQ block helps answer engines (X @kedytcom).
- *Developer name and In-App Purchase names* also display; promoted IAPs appear in search (not applicable while free).
- *Category:* primary and secondary are indexed; irrelevant categories are a rejection ground.

**Platform reach**

- *Mac (Apple silicon):* iPhone apps appear in the Mac App Store unless opted out. Check the setting for both apps
  (`asc web apps compatibility view` needs a web session; it could not be read today). Zone on Mac competes with Wispr
  Flow and Superwhisper on the desktop, where dictation demand is high ("voice dictation windows 11" and similar terms
  appear in Wispr's set).
- *Apple Vision Pro:* iPhone apps are available by default unless opted out.
- *iPad:* a universal build opens iPad search and iPad featuring.
- *App Clips:* little value for either app.

**System surfaces**

- *Siri AI, App Intents, App Shortcuts, Spotlight:* the Nov 3, 2026 Developer Preview lets any app's App Intents run
  inside Siri AI, adds "skills" that chain actions, and lets Siri AI surface any entity in the Spotlight semantic index.
  This is discovery outside the store and an editorial story.
- *Widgets, Live Activities, Controls:* editors look for new technologies; a Live Activity for a running agent turn or a
  dictation session is a credible featuring hook.
- *Personalized Collections and App Notes:* no application path; engagement is the lever (see playbook).

**Web and links**

- *Smart App Banner* on every product web page; *universal links* so shared links open the app; *campaign links*
  (`pt`, `ct`) on every post and README so App Analytics attributes installs.
- *Developer website and support URL:* keep them real and fast; they are what answer engines cite (78% of AI citations
  go to corporate websites when a source is cited, arXiv 2606.20065).

**Trust signals**

- *Privacy nutrition label:* "Data Not Collected" is a selling point for Prometheus (traffic goes from phone to your own
  computer over Tailscale). Keep it exact.
- *Accessibility Nutrition Labels:* declare only verified features; listed by Apple as a featuring factor.
- *Age rating:* answer honestly; new descriptors are due 2027-01-12. A broad rating (4+ or 9+) keeps the app eligible
  for more collections, but AI chat apps must account for generated content (guideline 1.2 now names AI content
  creation apps).

**Apple Ads on a tiny budget**

- Advanced has no minimum or maximum budget; Basic caps at $10,000 per app per month and charges per install
  ([Apple](https://ads.apple.com/app-store/help/apple-ads-basic/0001-compare-apple-ads-solutions)).
- At a few dollars a day: one exact-match brand campaign (cheap, blocks squatters bidding on your name), one category
  campaign of 10 to 20 exact terms, one discovery group with Search Match on at a low bid and every exact term as a
  negative. Move converting search terms into exact match weekly and into metadata at the next release.
- Search Match can eat most of a small budget at double the CPI (X @kemalbuilds). Expensive storefronts may give zero
  impressions at a low bid; Mexico and other smaller stores can be 3x to 4x cheaper (X @victorinpublic).
- Skip age and gender targeting: it removes keyword attribution from AdServices (X @Jinlikethedrink).
- Competitor keywords last and small.

**GEO / AEO (ChatGPT, Claude, Perplexity, Gemini, Google AI Overviews)**

- Evidence of the gap: niche brands appear in about 11% of relevant AI answers on first measurement versus 73% for
  household names ([arXiv 2606.20065](https://arxiv.org/abs/2606.20065)); engines show a "rich get richer" brand bias and
  fact-preserving rewrites alone gave negligible gains ([arXiv 2611.07614](https://arxiv.org/abs/2611.07614)); AI search
  over-weights earned third-party media ([arXiv 2509.08919](https://arxiv.org/abs/2509.08919)).
- So prioritize being mentioned by others: Reddit answers in relevant threads (disclosed), GitHub README and awesome
  lists, YouTube demos, comparison and "best of" pages, Product Hunt.
- On your own site: a ranked, dated "best iPhone dictation apps" or "Hermes Agent mobile clients" page that is honest about
  competitors, an "alternative to X" page per competitor, an FAQ that answers the literal questions people type.
  Content tactics that add citations, quotations and statistics improved visibility in the original GEO experiments
  (Aggarwal et al., [arXiv 2311.09735](https://arxiv.org/abs/2311.09735)), and adversarial-style tactics work in lab
  settings ([arXiv 2602.03608](https://arxiv.org/abs/2602.03608)) but are manipulation; avoid.
- `SoftwareApplication` / `MobileApplication` JSON-LD on the product page (name, operatingSystem iOS, applicationCategory,
  offers price 0, aggregateRating only if real, downloadUrl to the App Store).
- `llms.txt`: cheap to add, but Ahrefs found 97% of llms.txt files get zero requests and Google says it is not needed for
  AI Overviews ([Ahrefs](https://ahrefs.com/blog/llmstxt-study/)). Do it last.
- Make sure robots.txt allows OAI-SearchBot, ChatGPT-User, PerplexityBot, ClaudeBot and Google.
- Measure: ask "How did you hear about us?" in onboarding; ask the engines the literal questions monthly.
- Google opened an app directory inside Gemini and AI Mode for MCP-style apps (X @elliot_garreffa, Oct 31 2026). Not an
  iOS lever, but Zone's web/MCP surface could be listed there later.

## Q5. Gotchas and rejection risks per lever

| Lever | Risk | Rule / evidence |
| --- | --- | --- |
| Name with "Hermes" | Using another developer's product name in the app name or icon without approval is now explicitly banned. "Hermes" is also Hermes (Hermès) the fashion house's trademark and a parcel company. Use "for Hermes Agent" phrasing only in subtitle/description, ideally with Nous Research's blessing; keep "hermes" in keywords as compatibility, accepting some risk. | Guideline 4.1(c), added Nov 2025 ([news](https://developer.apple.com/news/?id=ey6d8onl)); Apple search doc bans "unauthorized use of trademarked terms" and "competing app names" in keywords |
| Keywords | Competitor names (Wispr, Otter, Superwhisper, Typeless), trademarks (Tailscale, ChatGPT, Claude), celebrity names, irrelevant terms | Apple search doc; 2.3.7 |
| Extra locales | English keyword dumps in foreign locales look like stuffing; visible to real users of that language | 2.3.7, 2.3 accuracy |
| CPP keywords | Silently cleared after a CPP version update; only existing keywords allowed | ASC help; X @RummenigeBV |
| Creative assets | No prices, no "#1" or unverifiable claims, no misleading references to other apps, all-ages | Guideline 2.3.14 (Oct 16 2026, [news](https://developer.apple.com/news/?id=92th7e5i)) |
| Hidden features / remote flags | Anything turned on after approval must be in the reviewed build and documented. Removal and account termination | Guideline 2.5.19 (Oct 16 2026) |
| AI features | AI content creation apps now sit under 1.2 (filtering, reporting, blocking, contact info); third-party AI data sharing needs disclosure and consent | 1.2 (Oct 2026), 5.1.2(i) (Nov 2025) |
| Screenshots | Must show the app in use; no alpha channel since Jul 8 2026 | 2.3.3; ASC release notes |
| Review prompts | Custom prompts and gating | 5.6.1; Apple ratings page |
| Ratings reset | Irreversible; few ratings deter installs | ASC help |
| Mac availability | iPhone layouts on Mac can earn bad reviews | Test before leaving it on |
| Apple Ads | Brand campaigns overstate value (people would have installed anyway) | X @Jinlikethedrink ([status/2127063292308775074](https://x.com/i/status/2127063292308775074)) |
| Creative asset video | One developer saw version updates stall while a video asset was live (see playbook) | Playbook, X reports |
| AEO | Fake listicles or hidden brand injection may work in labs but are manipulation and can backfire; sentiment framing flips 6.7x more often than mention | arXiv 2611.04005, 2606.20065 |

## Concrete next moves (proposals, nothing applied)

Prometheus, next version:
1. Name "Prometheus: AI Agent Remote", subtitle "Mobile client for Hermes Agent" (check 4.1(c) wording; "for Hermes
   Agent" describes compatibility rather than claiming the brand).
2. Keywords: drop words now in name/subtitle (ai, agent, remote, hermes if in subtitle), add ssh, llm, selfhosted terms,
   mobile, server, mac, linux, nous.
3. Add es-MX, pt-BR and fr localizations with translated descriptions and fresh keyword sets.
4. README: App Store badge with a `ct=github` campaign link; ask to be listed in Hermes Agent docs.

Zone, next version:
1. Name "Zone: Voice to Text Dictation" (keeps the top-volume phrase, swaps "Dictate" for the searched noun). Keep the
   subtitle "Meeting Recorder & Transcripts" or test "AI Keyboard & Meeting Notes"; drop "ai" from the name only if a
   locale slot carries it.
2. The real constraint is 3 ratings: wire `RequestReviewAction` after the 3rd successful dictation before any metadata
   work.
3. Keywords: remove words now in name/subtitle (meeting, recorder, transcripts overlap "transcription"), add voice typing,
   keyboard, memo, typing, whisper (generic model name, but brand-like; judge risk).
4. CPPs: "meeting transcription", "dictation keyboard", each with header asset and assigned keywords.
5. Website: "Best dictation apps for iPhone (2026)" and "Wispr Flow alternative for iPhone" pages with dated tables.

## Raw sources

Apple
- https://developer.apple.com/help/app-store-connect/reference/app-information/app-store-localizations
- https://developer.apple.com/app-store/custom-product-pages/
- https://developer.apple.com/help/app-store-connect/create-custom-product-pages/configure-multiple-product-page-versions
- https://developer.apple.com/app-store/search/
- https://developer.apple.com/app-store/getting-featured/
- https://developer.apple.com/app-store/ratings-and-reviews/
- https://developer.apple.com/help/app-store-connect/monitor-ratings-and-reviews/reset-an-app-overview-rating/
- https://developer.apple.com/help/app-store-connect/manage-app-information/manage-app-tags
- https://developer.apple.com/help/app-store-connect-analytics/acquisition/campaign-links/
- https://developer.apple.com/documentation/webkit/promoting-apps-with-smart-app-banners
- https://developer.apple.com/help/app-store-connect/manage-your-apps-availability/manage-availability-of-iphone-and-ipad-apps-on-macs-with-apple-silicon/
- https://developer.apple.com/help/app-store-connect/manage-your-apps-availability/manage-availability-of-iphone-and-ipad-apps-on-apple-vision-pro/
- https://developer.apple.com/help/app-store-connect/release-notes/
- https://developer.apple.com/news/?id=gdk2umrf (Siri AI open to all developers, Nov 3 2026)
- https://developer.apple.com/news/?id=92th7e5i (App Review Guidelines, Oct 16 2026)
- https://developer.apple.com/news/?id=vvzx6cul (bait-and-switch, Oct 16 2026)
- https://developer.apple.com/news/?id=ljpl7kyn (creative assets, Oct 5 2026)
- https://developer.apple.com/news/?id=yxkh08us (age rating descriptors, Nov 2 2026)
- https://developer.apple.com/news/?id=ey6d8onl (guidelines incl. 4.1(c), 5.1.2(i), Nov 13 2025)
- https://ads.apple.com/app-store/help/apple-ads-basic/0001-compare-apple-ads-solutions
- https://techcrunch.com/2025/06/14/the-app-stores-new-ai-generated-tags-are-live-in-the-beta

Monid / DataForSEO (run 2026-12-02, total about $0.06)
- `dataforseo /app-store/search` for "hermes agent", "ai agent remote", "voice to text", "dictation" (US, en), $0.0024 each
- `dataforseo /labs/app-store-keywords-for-app` for Wispr Flow (6497229487), Hermes Conduit (6790977764, twice), Prometheus
  (no data, too new); $0.012 flat plus $0.00012 per row
- Other usable endpoints: `everyinfra /app_store/keywords_for_app` and `/app_store/keyword_intersection` ($0.0115/call),
  `dataforseo /labs/app-store-app-intersection`, `/labs/app-store-bulk-app-metrics`, `litescrape /app-store/search`
  ($0.00015/call, rank checks), review endpoints (`litescrape /app-store/reviews` $0.00015/call)

X (read via `bird`)
- https://x.com/i/status/2116880073080893842 (@vovalukashov, phrase whole in name)
- https://x.com/i/status/2126296743159431678, /2128124276343537933, /2127886719936557171, /2126839308711567410,
  /2124193374903095354, /2115842610296185273, /2127063292308775074 (@Jinlikethedrink)
- https://x.com/i/status/2125779574349086757, /2126367196138045489 (@pfernan95dev, CPP per season, 90% search downloads)
- https://x.com/i/status/2125299117098168639 (@RummenigeBV, CPP keywords cleared)
- https://x.com/i/status/2105737260394053848 (@pfernan95dev, per-country keyword fields)
- https://x.com/i/status/1771235558162907549 (@mstdayoub, US extra locales)
- https://x.com/i/status/1906798658546536545 (@onmyway133), /2109309308370653577 (@DevaiahShrithan), /2089653539702255899 (@kedytcom)
- https://x.com/i/status/2112883921377518042 (@victorinpublic, Mexico CPI)
- https://x.com/i/status/2120083429240803815 (@kemalbuilds, Search Match cost)
- https://x.com/i/status/2128086502261326040 (@apptierlist), /2127862802538995917 (@PopCata350599)
- https://x.com/i/status/2122336389861876070 (@szamski, Mac keywords)
- https://x.com/i/status/2121249731955560697 (@chddaniel, Tally AEO)
- https://x.com/i/status/2114421169965216162 (@kedytcom, FAQ in description)
- https://x.com/i/status/2115816688687968420 (@0xbono), /2111459717734420919 (@KevinVaghasiya5) (Oct 16 guideline changes)
- https://x.com/i/status/2116584817164722467 (@elliot_garreffa, Gemini app directory)
- https://x.com/i/status/2127762728840290654 (@jyriso, review gating)

Research
- arXiv 2606.20065, Generative Engine Optimization at Scale (2026)
- arXiv 2611.07614, The Popular Get More Popular: brand bias in generative search (2026)
- arXiv 2509.08919, GEO: How to Dominate AI Search (2025)
- arXiv 2602.03608, CORE: controlling output rankings (2026); arXiv 2611.01126, LIVE-GEO (2026); arXiv 2611.04005 (2026)
- arXiv 2311.09735, GEO (Aggarwal et al.)
- arXiv 2002.03552 (review responses, citing Hassan et al. on 6x rating updates)
- arXiv 1506.06857, promotions on Apple's App Store
- Huang and Bashir 2017, doi 10.2196/mhealth.6827; Pereira-Azevedo et al. 2016, doi 10.2196/mhealth.5738
- Ahrefs llms.txt study: https://ahrefs.com/blog/llmstxt-study/

Reddit
- (see section appended below)
