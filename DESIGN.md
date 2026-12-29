---
name: Prometheus
description: Native iPhone remote for Hermes Agent. Thermocline with a Classic option.
colors:
  bg-light: "#E4E0D7"
  bg-dark: "#000000"
  surface1-light: "#EEEAE1"
  surface1-dark: "#151515"
  surface2-light: "#F5F1E7"
  surface2-dark: "#222222"
  surface3-light: "#DCD8CF"
  surface3-dark: "#2D2D2D"
  text-light: "#13181D"
  text-dark: "#EBE7DE"
  text2-light: "#474047"
  text2-dark: "#B5AEA5"
  text3-light: "#645C64"
  text3-dark: "#9D959D"
  lead-light: "#186377"
  lead-dark: "#5FA4B9"
  link-light: "#186377"
  link-dark: "#5FA4B9"
  silver-light: "#526162"
  silver-dark: "#ABBBBC"
  spark-light: "#AE6B00"
  spark-dark: "#F4B21F"
  danger-light: "#CE0A04"
  danger-dark: "#E62F10"
  success-light: "#4B6801"
  success-dark: "#A3C54F"
  classic-accent-light: "#8e5200"
  classic-accent-dark: "#f5b942"
rounded:
  panel: "12px"
  message: "18px"
spacing:
  micro: "4px"
  small: "8px"
  medium: "12px"
  gutter: "16px"
  section: "24px"
  touch: "44px"
---

## Visual system

Prometheus uses Thermocline over native SwiftUI navigation, lists, forms, and keyboard behavior. The reference is Thermocline's `examples/preview-b2.html`. Finch paper is warm stone with deep wing-blue controls; Dark uses a true OLED-black canvas, neutral elevated surfaces and a lifted deep-wing-blue tint. Ash remains an optional Dark canvas. Both are first-class modes. `App/Sources/Views/Thermocline.swift` is vendored from afahmi1/thermocline. The app uses v1.1 SwiftUI tokens. The status dashboard uses the v1.4 stylesheet and v1.3 appearance picker. Do not edit those values. `DesignSystem.swift` maps the tokens to app roles.

Settings > Appearance shows theme previews and applies the selection live. Thermocline is the default (`appTheme`). Its Mode is Match iPhone, Light or Dark (`appMode`). Choose an accent (`appAccent`) from labeled swatches, including Silver. Thinking indicators follow that tint in Thermocline. Classic defaults to adaptive system surfaces and the original amber `AccentColor`; the previous Paper, Ash, Black, Match iPhone and accent choices remain available under Classic with their prior preferences, including the Liquid Glass toggle.

## One loud thing per screen

Carried over from Abduel's own site in December 2026. Each screen has one line in the display face, Dela Gothic One (`HMDisplay`, `hmStatement`), and everything else is quieter:

- Tabs: the large title at 40 pt, capped at 54. Status is the exception: its title goes small and the state is the statement ("Needs a look.").
- Status numbers, a provider's fullest limit, empty and error states, and the name on sign-in also use it.
- Never on body copy, labels, buttons, section headers, chat text, or on anything a person typed: the bundled file is Latin only. A page opened from a tab keeps a small title (`hmPageTitle`).
- It stops growing at accessibility 2 and then shrinks to fit, so a word never breaks.
- A statement is a claim. "All good." needs a fresh, healthy report from a Mac that answers and accepts this phone. Before that come "Sign in again.", "No answer.", "Out of date.", "Down.", "Checking." and "Not sure." (`StatusView.statement`).

## Materials and type

- Light is paper with fine grain under one soft lamp from the upper left (surface-2 at 40%). Dark leaves the OLED canvas untinted by bloom, wash or grain. A presented sheet in Dark uses surface-1 with surface-2 cards (`thermoclineCanvas`), so it has an edge against the black behind it.
- Glow is a reading in Dark. The bubble, send and primary buttons, the Color orb and the selected chip glow in the accent. The bubble's bloom falls downward, because transcript cells clip at the bubble's top edge. A bot's disc keeps a close glow at rest (35%, radius 4); while the bot works it gets a ring in both modes and a wider bloom in Dark. Never glow a neutral card, text or a descendant of a haloed shape.
- The canvas fades over the last rows above the floating tab bar, and lists end 32 pt higher to clear it. A page of rows under the tab bar asks for this with `hmCanvas(tabEdge: .always)`. Other pages in a tab get the fade alone, when a tab bar really is under them, so chats and sheets never do. A page of text that already ends above the bar passes `.none`, and so does a sheet with a bottom toolbar, which measures like a tab bar. Do not switch branches inside `HMCanvas` on a value that changes while a screen is up: that rebuilds the list and loses the reader's place. The filter strip fades at its right edge the same way.
- Use surface-2 rows on paper and surface-1 grouped rows on black, with hairline separators. Plain inbox rows leave the dark canvas exposed. Glass belongs on bounded controls and cards; use one layer of material with a surface tint, an ink hairline and a restrained edge highlight. Reduce Transparency replaces the material with solid surface-1. Do not put glass on glass, glow on text, or use black drop shadows in light mode.
- Navigation retains native large titles. Section headers (`HMHeader`) are uppercase 11 pt mono labels with 1.3 pt tracking in text-3; Abduel kept them on 2026-12-28 after seeing plain ones. Metadata, code, and tabular figures use SF Mono (JetBrains Mono if registered); body type stays SF Pro. Let controls and summaries stack at accessibility sizes instead of compressing their contents.
- Pair the selected accent’s `fill` with its `onFill` ink for solid controls and bubbles, and use `tint` for foreground and focus. Use `link` for links, `success` and `danger` for state marks, and text or `warm` for warning copy. Beak red is a mark, not body copy. Gold is never body copy: reserve one `spark` fill or symbol per screen, such as the Horizon-eye dot or a single usage warning. Do not use color as the only state signal.

## Screens

- Chats: a capsule search field with a hairline and a lead focus ring; filter chips use the same palette with a lead tint when filtering. A row is a title, the preview, and one quiet mono line: bot, source, pinned messages, cost, and the model only when it is not that bot's usual one. On the bare canvas space separates rows; on a card a hairline does. Hairlines return at accessibility sizes. First-run uses the Horizon-eye; errors offer a quiet bordered retry.
- Transcript: assistant copy stays unboxed. Outgoing messages use 18 pt continuous corners and opaque lead fill. Code sits in a surface-3 well with a surface-1 header. Pinned and composer bars use the canvas in Dark and restrained glass in Light, with a hairline. The composer field is solid so it doesn't stack glass; the send arrow is on-lead with a soft glow on its disc. A beak-colored dot accompanies the live label.
- Status answers in order: the statement on the bare canvas with a state dot and one plain line above it, what needs a look, what is running, the counts and the connection strip, then the rest. A failing job and an incident are both listed even when they look like the same problem, because the Mac does not link them. Every title starts on the card's text edge, with no icons in front. The strip draws only checks that happened. Provider usage uses the 2 pt on / 2 pt off finch track with an explicit percentage beside it. At most one warning window uses gold; other warnings use warm, and critical windows use beak red.
- Connection popover: a state dot beside the gateway name, the address in mono, then one battery card on a quiet surface: the level in mono, what the battery is doing on the same line, a 4 pt lead track that turns beak red below 20% on battery, and health and cycles as a mono label. Actions sit side by side and stack at accessibility sizes; no label breaks inside a word.
- Bots, Projects, Settings and management sheets: grouped rows, quiet solids rather than repeated glass, and the same mono section labels. Settings and Add-ons rows have no icon tiles; the Mac's tile is the only one, solid while it answers. The tab badge is Crown, not red: it counts news as well as incidents. Sign-in opens with the Prometheus mark beside one plain line, then the name; the example address is text-3, so it does not look filled in. No workflow or navigation changes for decoration.

First loads of Chats, Bots, Projects and Status show placeholder rows shaped like the rows that are coming (`HMLoadingRows`): text-3 bars at 20%, breathing slowly on the large curve and still under Reduce Motion, read by VoiceOver as one "Loading" element. Spinners stay for paging, in-row work and search.

Keep native navigation, swipe actions, and keyboard safe areas; use 44 pt targets for standalone controls. Custom motion uses the Thermocline curves at 120, 200 or 320 ms, without bounce; honor Reduce Motion. Review light, dark, Classic and accessibility text sizes.

Widgets have one look, Thermocline's, for both themes: state words are ink and only the mark beside them has color.

## Offline screenshot QA

Launch the Debug simulator app with `-HMDemo 1 -HMTab N` (0 Chats, 1 Bots, 2 Projects, 3 Status, 4 Settings). The fixture transport keeps requests in-process and does not use a bridge or a real credential. Use `-HMOpenChat default/demo-thermocline` for the transcript, `-HMDemoDraft 1` for the active send control, `-HMDemoLive 1` for a running tool and `-HMDemoApproval 1` with Live for the approval sheet. `-HMTab 4 -HMSettingsScroll accent` opens Settings on the accent swatches; use `thinking` instead for Sprites. Add `-HMDemoKaomoji 1` with Live to check the status row and thinking stream with `-hm.kawaiiFaces 1` or `0`. `-HMSpriteFrames salmon` (or `macaw`, `trout`) shows all eight frames directly. `-HMOpenProvider openai-codex -HMUsageScrollAccount 1` shows the warning bar from Status. `-HMOpenProjectEditor 1` opens management from Projects; `-HMShowSignIn 1` shows sign-in without changing accounts. `-HMDemoLatency <ms>` delays every sample request, which shows the first-load placeholder rows on a clean install. Use `-HMDemoFinishAfter N` with Live to finish a reply after N seconds. `-HMDemoDir <directory>` loads transcript fixtures and older pages. Adding `-HMDemoHistoryReplay 1` replays tool events when the fixture directory contains a `checkpoint` file. `-HMLogGeo YES` logs scroll geometry and saves landing screenshots in the simulator app’s Documents directory. None of these fixture switches are available in Release.
