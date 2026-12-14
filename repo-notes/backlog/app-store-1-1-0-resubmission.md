# 1.1.0 App Store resubmission (as of 2026-12-06)

Build 91 (PR #111) is on TestFlight in Prometheus Internal and Developer Builds. ASC build id 9cf4464a-88fc-4490-93fd-571e03ea7d11, processing VALID.

Version 1.1.0 (8be08aed-8f55-47c1-96aa-2be7f2e4a401) is REJECTED. Submission 323fcff8-1b70-4bcb-9966-970fa1310c34 has one REJECTED item. Apple's reason is only readable in the Resolution Center, which needs an Apple web session (`asc web auth login --apple-id ...`, interactive 2FA). Nobody has read it yet.

Build 91 fixes the likeliest 5.1.2 issue: keyboard sign-in skipped the "Where your messages go" consent. It also keeps Sample Mode fully offline.

To resubmit: read the message, fix anything that is not in build 91, attach build 91 to version 1.1.0, mark the item resolved (`asc review items update --id ... --resolved true`), reply in the Resolution Center, then submit.

Xcode's Apple account session had expired, so `exportArchive` upload failed with "Failed to Use Accounts". Workaround used: export with destination=export, then `asc builds upload --ipa` (API key, no Xcode login).
