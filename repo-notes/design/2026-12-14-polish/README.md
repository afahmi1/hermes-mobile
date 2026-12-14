# Polish pass, December 14, 2026

Job: make every screen feel finished at every theme, mode, text size and state, inside the existing Thermocline and Classic languages. One idea ran through the pass: **a screen keeps its shape**. Choices stay in view, rows keep their names, alignment holds from row to row, loading looks like what is coming, and empty or failed states still offer a real button. No new tokens, no navigation or behavior changes.

Captured in Sample Mode (`-HMDemo 1`) on a dedicated iPhone 18 Pro simulator, iOS 27.2. Screenshots live beside this file on disk (PNGs are not committed).

- `before/` and `after/`: `<screen>-<config>.png`
- `pairs/`: before on the left, after on the right, for every change below
- Configs: `tl` Thermocline Light, `td` Thermocline Dark, `cl` Classic Light, `cd` Classic Dark, `tax` Thermocline Light at accessibility extra large text
- Screens: `signin`, `chats`, `chats-empty`, `chats-error` (clean install, `-HMDemoEmpty` and `-HMDemoError`), `transcript`, `draft`, `live`, `approval`, `runtime` (Model & Effort), `bots`, `projects`, `status`, `settings`, `addons`; after also has `load-*` (first-load placeholders with `-HMDemoLatency 8000`), `whatsnew-*` and `context-tl`

## Audit

Ranked by what a person notices first. Status: Fixed, Kept (looked at, right as is), or Left (out of this pass's scope, with the reason).

| # | Screen | Finding | Evidence | Status |
|---|---|---|---|---|
| 1 | Model & Effort sheet | The effort chips scrolled sideways and were cut mid-word ("Mediu"). The selected level, usually High, sat off screen, so the sheet never showed the current effort. | `before/runtime-*.png` | Fixed: chips wrap onto two lines; all nine levels and the selection are visible |
| 2 | Model & Effort sheet | A model with no price on record drew an em dash placeholder in its cost column. | `before/runtime-tl.png` | Fixed: the column is empty |
| 3 | Chats | Row separators started at different places: under the pin label on pinned rows, near the avatar initial on the rest. The list looked misaligned on its first screen. | `pairs/chats-rows-tl.png` | Fixed: every separator starts under the title |
| 4 | Chats | A wide gap between the pin mark and "2 pinned messages" (List's default label spacing). | `before/chats-tl.png` | Fixed: the mark sits next to its words |
| 5 | Chats | Filter chips were spoken by a different name than they show ("Conversations" for Inbox, "Hermes apps" for Apps), which breaks Voice Control ("Tap Inbox") and confuses VoiceOver users. | accessibility tree dump | Fixed: label is the chip's word, the explanation is the hint |
| 6 | Chats | Filter chips were 32 pt tall with a 32 pt tap area. | accessibility tree dump | Fixed: 6 pt of tap padding inside each chip (and the bot menu chip) makes the tap area 44 pt; chips look the same and the strip is 4 pt taller. Checked by tapping 4 pt above a chip |
| 7 | Chats | Chip selection animated with a fixed spring that ignored Reduce Motion. | code | Fixed: theme motion, still under Reduce Motion |
| 8 | All | Prometheus icons were read by VoiceOver as asset names ("Icons/pin"). | accessibility tree dump | Fixed: they are decorative; every icon-only control already has its own label |
| 9 | Add-ons | Names gave way to the trust badge ("3D print che..."); at large text the name was cut to "D..." and "Update" broke inside the word. | `pairs/addons-tl.png`, `pairs/addons-tax.png` | Fixed: the badge moves under the name when both do not fit; at accessibility sizes the row stacks with its action below |
| 10 | Add-ons | Trust badges were fixed 10 pt type in system orange or green on a tint: failed contrast and never grew with Dynamic Type. | `before/addons-tl.png` | Fixed: the theme's status chip (colored mark, scaled words); Classic gets the same mark with scaled text. "Set up" uses the warning text color |
| 11 | Status | At accessibility sizes the 44 pt state disc took a third of the row and the headline wrapped a word per line. | `pairs/status-tax.png` | Fixed: the mark becomes a dot on the headline's first line |
| 12 | Status | The overview's state color was system orange or red, off the Thermocline palette. | `pairs/status-tl.png` | Fixed: warm for needs a look, beak red when down (DESIGN.md state rule) |
| 13 | Chats, Projects (Classic) | Empty and error actions ("New chat", "Try again", the suggestion's Keep and Dismiss) rendered as plain text, not buttons. | `pairs/empty-classic.png`, `pairs/error-classic.png` | Fixed: prominent and bordered system styles |
| 14 | Chats (Classic) | Once the action became a real button, the system empty view cut its message to one line inside the list row. | found while fixing 13 | Fixed: the message wraps |
| 15 | Chats, Bots, Projects, Status | A first load showed a lone spinner and label, then the layout jumped when rows landed. | `after/load-*.png` | Fixed: placeholder rows shaped like the real rows, breathing slowly, still under Reduce Motion, one "Loading" element for VoiceOver |
| 16 | What's new | Collapsed builds read as "Build 90, 1" to VoiceOver. | code | Fixed: "Build 90, 1 change" |
| 17 | What's new | At accessibility sizes item text flows under its icon. | `after/whatsnew-tax.png` | Kept: this is the system Label layout at those sizes |
| 18 | Transcript | Content scrolled under the bar shows, blurred, in the band between the navigation bar and the pinned bar. | `before/draft-tl.png` | Kept: the system scroll edge effect; changing it means touching the transcript's scroll host, which another task owns |
| 19 | Transcript | The "Worked 52s · 1 command" disclosure row is about 26 pt tall. | accessibility tree dump | Left: the transcript row geometry feeds the scroll anchoring under repair in the bug-fix task; raising it there risks the landing math |
| 20 | Transcript | Thinking status height, Latest jump motion and keyboard dismissal. | review finding 23 | Left: owned by the bug-fix task |
| 21 | Composer | `-HMDemoAttachMenu` shows the + menu's items crowded in a sheet. | `before` capture | Kept: a debug-only screenshot stand-in; the shipped control is the system Menu |
| 22 | Sign-in | Clean at every config. | `before/signin-*.png` | Kept: owned by the consent and sign-in task, not edited |
| 23 | Settings, Bots, Projects, Context, approval sheet | Spacing, type hierarchy, contrast and large-text stacking hold in all five configs. | `after/*` | Kept |

Haptics, checked and kept: send (light impact), reply finished (success), reply failed (error), selection ticks in the model sheet and Appearance, a light impact when Hermes asks a question.

## Before and after

| Change | Pair |
|---|---|
| Effort levels all visible, selection in view (Thermocline Light) | `pairs/runtime-effort-tl.png` |
| Same, Classic Dark | `pairs/runtime-effort-cd.png` |
| Chats separators under the title, pin mark beside its words | `pairs/chats-rows-tl.png` |
| Add-on names whole, trust as a mark beside scaled words | `pairs/addons-tl.png` |
| Add-ons at accessibility size | `pairs/addons-tax.png` |
| Status headline at accessibility size | `pairs/status-tax.png` |
| Status overview in theme colors | `pairs/status-tl.png` |
| Classic empty state with a real button and a wrapping message | `pairs/empty-classic.png` |
| Classic error state with a real button | `pairs/error-classic.png` |
| First-load placeholders (new, no before state besides a spinner) | `after/load-chats-td.png`, `after/load-bots-tl.png`, `after/load-status-td.png`, `after/load-projects-cl.png` |

Every other `before/X.png` has an `after/X.png` with the same name for a full-screen comparison.

## How to reproduce

```bash
udid=<your simulator>
xcrun simctl launch "$udid" wtf.zayd.hermesmobile -HMDemo 1 -HMNoWhatsNew 1 -appTheme thermocline -appMode light \
  -HMTab 0 -HMOpenChat default/demo-thermocline -HMOpenRuntime 1      # Model & Effort sheet
# First-load placeholders: uninstall, install, then launch with -HMDemoLatency 8000 and screenshot within 3 s.
# Empty and error inbox: on a clean install, -HMDemoEmpty 1 or -HMDemoError 1 (a cached inbox hides both).
xcrun simctl ui "$udid" content_size accessibility-extra-large      # large text
```

## Notes for the next pass

- The hot reload engine crashes the app when a view's body type changes (adding a modifier such as `.labelStyle`). AGENTS.md already says to rebuild for signature changes; this counts as one.
- Hot reload re-applies `-HMOpenChat` after each reload, so iterate on the Chats list from a launch without it.
- `.contentShape(Capsule().inset(by: -6))` made the accessibility frame 44 pt but did not extend hit testing past the chip's frame inside the horizontal scroller. Padding inside the button did. Verify tap areas with a real tap near the edge, not the accessibility frame.
- `axe describe-ui` returned a stale tree for later launches in this session; the first dump per boot was reliable.
