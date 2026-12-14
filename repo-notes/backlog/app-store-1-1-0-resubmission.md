# 1.1.0 App Store resubmission (as of 2026-12-14)

**Status:** 1.1.0 (92) resubmitted 2026-12-14 03:04 PST, submission 323fcff8-1b70-4bcb-9966-970fa1310c34, WAITING_FOR_REVIEW. ASC build id 4aff264c-f7ba-4f19-8f3f-9a5d98f0916e. Code is tag `build-92` (PR #112).

## What Apple said (Dec 4, build 89, reviewed on iPad Air 11-inch M3)

- **5.2.5:** "Terms for iPhone in the app subtitle in an inappropriate manner."
- **5.1.1(i) / 5.1.2(i):** the app shares personal data with a third-party AI service without saying what is sent, naming who receives it, and asking permission first. Putting this only in the privacy policy does not count.

The old review notes sent the reviewer to Sample Mode, which showed no consent at all. So even build 91's sign-in notice was never seen, and it only said "the model provider you configured", without naming the provider.

## What build 92 changed

- **Subtitles:** none of the 50 subtitles mentions iPhone ("Hermes Agent chat, anywhere"), and mac/macos are out of the keywords.
- **Named-provider permission sheet** (`App/Sources/AIConsent.swift`, `Views/AIConsentSheet.swift`):
  - It is gated on every send path, also shows in Sample Mode, and is remembered per provider.
  - It names the chat's current provider and any pending switch target. An early version named only the bot default, which was wrong for chats switched to another provider; a UI test caught it.
- **Settings > Privacy** lists allowed providers and can withdraw them.
- **PRIVACY.md** has an "AI providers" section, live on GitHub main.
- **Review notes** (`docs/app-store/review/1.1.0-review-notes.txt`) say exactly where to see the sheet. A screenshot is attached to both the review details and the Resolution Center reply (`1.1.0-resolution-center-reply.txt`).
- **New screenshots** (`docs/store/`) and copy for all 50 locales were pushed to the 1.1.0 version.

## How it was done (repeatable)

- **Reading the Resolution Center without `asc web auth`:** the logged-in debug Chrome on 9222 can fetch `/iris/v1/resolutionCenterThreads?filter[reviewSubmission]=<id>` and then `/iris/v1/resolutionCenterThreads/<thread>/resolutionCenterMessages?include=rejections` from an appstoreconnect.apple.com tab.
- **Replying:** the submission page's "Reply to App Review" form. Fill the textarea with the native value setter and attach files with `DOM.setFileInputFiles`.
- **`asc` keychain access:** after `brew upgrade asc` the keychain refuses access (-25293), because the grant was for the old binary. Run `source ~/.asc/ascenv.sh` (API key file) first, or run `asc auth status --validate` once in Terminal and choose Always Allow.
- **Upload:** archive, export with destination=export, then `asc builds upload --ipa`. Then `asc versions attach-build`, `asc review items update --resolved true`, and `asc review submissions-submit --confirm`.

## Next

- Build 93 is main after PR #112, plus Live Activities, widgets and Shortcuts, plus the visual and accessibility polish. Before a release build, register App ID `wtf.zayd.hermesmobile.widgets` with App Groups (`group.wtf.zayd.hermesmobile`). See `docs/system-surfaces.md`.
- The default push relay cannot carry Live Activity updates yet (Worker change plus a privacy decision); see `docs/system-surfaces.md`.
