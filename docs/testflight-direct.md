# Ship Prometheus to TestFlight from this Mac

One command takes a git ref to a build in TestFlight:

```
hm-testflight ship              # origin/main, the zayd profile
hm-testflight ship feat/x       # any ref, local or remote (or --ref feat/x)
```

It fetches, exports exactly that commit to a scratch folder, checks the signing setup, archives Release, checks
all four bundles, signs an IPA, checks it again and uploads it. It never submits anything for App Review and never
attaches a build to a store version.

Commands: `check` (read-only preflight), `ship`, `status`, `kit-add` (manual signing), `key-add` and `bootstrap`
(cloud signing). `ship --dry-run` prints every command and changes nothing. `ship --no-upload` stops before the
upload. `ship --unsigned` needs no signing at all and checks the four bundles' IDs and build number.

Two ways to sign, chosen per profile by `ZAYD_SIGNING` (or `OWN_SIGNING`) in `~/.config/hm-testflight/config.env`:

- `manual` (the main path): Zayd's Apple Distribution certificate in your login keychain and four App Store
  profiles. No API key. The upload signs in as the Apple ID in Xcode > Settings > Accounts.
- `cloud` (the default when unset): a team API key with the Admin role signs with the team's cloud-managed
  certificate and uploads through `asc`. See the alternatives below.

## Main path: Zayd's certificate and profiles

Zayd made these for this Mac on Dec 16 2026. All of it is good until Dec 17 2027:

- Certificate `Apple Distribution: ZAYD KHAN (9H224CYHBX)`, SHA-1 `C9C21602955791BC34F48BFF71E9279DE8E47C43`.
- Profiles: `Prometheus App AppStore Abdul` (`wtf.zayd.hermesmobile`), `Prometheus Share AppStore Abdul` (`.share`),
  `Prometheus Notification AppStore Abdul` (`.notification`), `Prometheus Widgets AppStore Abdul` (`.widgets`).
- His kit folder (profiles, the `.p12`, his own script and README) is in `~/.config/hm-testflight/kit/`.

One-time setup:

1. `hm-testflight kit-add ~/.config/hm-testflight/kit`. It installs the four profiles where Xcode reads them
   (`~/Library/Developer/Xcode/UserData/Provisioning Profiles/<UUID>.mobileprovision`) and records
   `ZAYD_SIGNING=manual`, `ZAYD_CERT_SHA1` and `ZAYD_PROFILE_APP`, `_SHARE`, `_NOTIFICATION`, `_WIDGETS` in config.
   It skips profiles for another team or bundle, development profiles and expired ones. It never opens the `.p12`.
2. If the certificate is not in the keychain yet, kit-add prints one command to run yourself:
   `security import '<kit>/<name>.p12' -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign`.
   A dialog asks for the `.p12` password Zayd sent. Type it there. Never put it on a command line or in a chat.
3. Xcode > Settings > Accounts: add your Apple ID, the one on Zayd's team. The upload signs in with it.
4. `hm-testflight check`. The first use of the private key can show a prompt at the Mac ("codesign wants to sign
   using key ..."). Type the Mac's login password and click Always Allow. codesign prints nothing while it waits,
   so check gives up after 20 seconds and says what to do. A new Mac or a re-imported `.p12` asks once again.

What `check` reports in manual mode, one line each. Any MISS fails it; `ship` runs the same checks first and stops
before the archive.

- `certificate`: the SHA-1 is a valid identity in the keychain (`security find-identity`), with its expiry.
- `targets`: the repo's `.entitlements` files are exactly the four signed bundles. A new target needs a profile.
- `profile app|share|notification|widgets`: installed, an App Store profile (no devices, `get-task-allow` false),
  lists the certificate, matches the bundle ID and team, not expired. WARN under 45 days: Zayd must issue new ones.
- `entitlements ...`: the profile grants every entitlement the target's `.entitlements` asks for at the ref
  (`$(AppIdentifierPrefix)`, bundle IDs and `APS_ENVIRONMENT` filled in as a Release build does). A new capability
  fails here by name, before a 3-minute archive. Ask Zayd for new profiles, then `kit-add` them.
- `private key`: signs a throwaway copy of `/usr/bin/true` within 20 seconds. A dry run skips this.
- `Xcode account`: an Apple ID is signed in to Xcode. It is never printed.
- `store version`: the version on sale. WARN in check, a stop in ship (see the version guard).

What `ship` does in manual mode:

1. Fetch. 2. Build number. 3. Signing and store version checks. 4. Export the ref into scratch and write its
   `Signing.xcconfig` (team, bundle ID, build number, `--marketing-version` if given).
5. Archive with `DEVELOPMENT_TEAM=9H224CYHBX CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Apple Distribution"`, one
   `PROFILE_<bundle id with dots as underscores>=<profile name>` per bundle and
   `'PROVISIONING_PROFILE_SPECIFIER=$(PROFILE_$(PRODUCT_BUNDLE_IDENTIFIER:c99extidentifier))'`. Each target finds
   its own profile. The Swift packages match no `PROFILE_` setting and get none, which is what they need.
6. Check the archive. 7. Export a signed IPA: `ExportOptions-export.plist` with `signingStyle manual`,
   `signingCertificate <SHA-1>` and a `provisioningProfiles` dict. 8. Check the IPA (team, entitlements,
   `aps-environment` production, App Store profile, expiry). `--no-upload` stops here.
9. Upload: the same export options with `destination upload`. xcodebuild signs in as the Xcode account. No API
   key, no altool.
10. Record: the state file, the annotated tag `build-N` on the shipped commit pushed to origin (skipped with a line
    if it exists), and the archive moved to `~/Library/Developer/Xcode/Archives/<yyyy-mm-dd>/`, so its symbols
    outlive the scratch folder and Xcode's Organizer lists it.

This recipe shipped 1.1.1 (93) on Dec 17 2026. Without an API key the tool cannot watch processing, add the build to
a tester group or set What to Test. It prints the What to Test text instead. Look in the TestFlight app, or App
Store Connect > Apps > Prometheus > TestFlight. Processing takes 5 to 30 minutes.

**Build numbers** are shared with Zayd. Without a key App Store Connect is not asked, so the number is one above
`CURRENT_PROJECT_VERSION` on `origin/main`, every `origin/zayd/*` tip and the ref, every `build-N` tag, and the last
ship from this Mac. The pushed tag tells every Mac and Zayd which number is taken. A build Zayd uploads without a tag
makes Apple refuse the repeat with ITMS-90189: run again with `--build <N+1>`. After a ship, a PR sets
`CURRENT_PROJECT_VERSION = N` in `Base.xcconfig`.

**The version guard.** Apple refuses a build whose version is not above the one on sale. `ship` reads the live
version from `https://itunes.apple.com/lookup?bundleId=wtf.zayd.hermesmobile` (public, no login) and stops before the
archive with the `--marketing-version` to pass. A failed lookup warns and goes on. The lookup can lag a release by a
few hours and cannot see a version that is approved but not yet on sale; Apple's own refusal (ITMS-90186 with
ITMS-90062) is the backstop.

## Alternative: cloud signing with a team API key

Set `ZAYD_SIGNING=cloud` (or leave it unset). Zayd would send this:

> Can you set my App Store Connect role to Developer, then make one Team API key with Admin access
> (Users and Access > Integrations > App Store Connect API > Team Keys > +) and send me the .p8 file,
> its Key ID and the Issuer ID privately, so I can upload Prometheus builds to TestFlight myself?

Then `hm-testflight key-add ~/Downloads/AuthKey_<KEYID>.p8 --issuer <issuer-id>` moves the key into
`~/.appstoreconnect/private_keys` (mode 600) and records its IDs. Set `ZAYD_GROUP` to an internal TestFlight group you
are in. Then `check`, `bootstrap` and `ship`. This mode also waits for processing, adds the build to the group, sets
What to Test, reads the version train and the highest build from App Store Connect, and tags `build-N` locally
without pushing. `bootstrap` on Zayd's team only prints what it would register until `--yes`; `ship` stops before
the archive while an App ID or capability is missing, for the same reason.

Why that key: Xcode's command line cannot use the account signed in to Xcode for cloud signing ("No Accounts"), so
it signs with the key. Exporting with the cloud-managed certificate needs an Admin key; a Developer or App Manager
key fails with "Cloud signing permission error" [4][5]. `xcodebuild` also needs an issuer ID, which only team keys
have, and only an Account Holder or Admin can make team keys [2]. The key never came, which is why manual signing
is the main path.

## Alternative: your own app

The `own` profile uploads `local.abduel.HermesMobile` under your own team (3HKR2R87JR), fully apart from Zayd.
One-time steps, in the order with the fewest trips:

1. App Store Connect > Users and Access > Integrations > App Store Connect API > Request Access. Apple reviews this
   case by case [2]. Do steps 2 and 3 while you wait.
2. APNs key: Certificates, Identifiers & Profiles > Keys > + > tick Apple Push Notification service (APNs) >
   Configure > Production, Team Scoped > Register > Download [7][8]. Bridge settings (names only):
   `HERMES_MOBILE_APNS_KEY_PATH`, `_KEY_ID`, `_TEAM_ID`, `_TOPIC` (`local.abduel.HermesMobile`), then
   `Bridge/install.sh` and the doctor.
3. App record: Apps > + > New App [9]. Name: a free one ("Prometheus" is taken). Bundle ID
   `local.abduel.HermesMobile`. SKU: anything unique.
4. Once API access is approved: a team key with Admin access, then
   `hm-testflight key-add ~/Downloads/AuthKey_<KEYID>.p8 --issuer <issuer-id> --profile own`, `check --profile own`,
   `bootstrap --profile own` and `ship --profile own`. `OWN_SIGNING=manual` also works with your own distribution
   certificate and profiles.

Build numbers here are `<repo build> * 1000 + n` (93001, 93002, then 94001): unique, rising, no commit. It is a second
app with its own icon and sign-in. The push relay signs only for Zayd's bundle, so push comes only from the bridge
with your APNs key. No store listing, and TestFlight builds expire after 90 days [6].

## Review rules and the version train

Internal testers (App Store Connect users on the team) need no TestFlight App Review: a build is ready once
processing ends. External groups send the first build of a version to TestFlight App Review [6].

1.1.0 is live in the App Store (the public lookup says so), so its train is closed: uploads of 1.1.0 fail with
ITMS-90186 and ITMS-90062, whatever the build number [3][10]. 1.1.1 (93) went to TestFlight from this Mac on Dec 17
2026, and `Base.xcconfig` says 1.1.1 (93). A version waiting for review still takes TestFlight uploads; once it is
approved, raise `MARKETING_VERSION` (a PR), or pass `--marketing-version` for a TestFlight-only build.

## Trouble

- **check says "codesign waited 20s"**: a keychain prompt is open at the Mac. Type the login password, click Always
  Allow, run check again.
- **A profile or entitlements MISS**: the line names the profile or the entitlement. Ask Zayd for new profiles and
  `kit-add` the folder he sends. Expiry is Dec 17 2027; check warns from 45 days before.
- **"No Accounts" or the upload asks to sign in**: add your Apple ID in Xcode > Settings > Accounts.
- **Build number already used** (ITMS-90189): someone uploaded that number. `ship --build <N+1>`.
- **Version closed** (ITMS-90186): see the version train above.
- **Locked Mac**: codesign fails with `errSecInternalComponent`. `ship` refuses to start while the screen is
  locked and keeps the Mac awake until it ends.
- **Cloud signing permission error** (cloud mode): the key is not Admin. A key's role cannot change [2].
- **Export compliance**: `Info.plist` sets `ITSAppUsesNonExemptEncryption` to NO, so builds do not wait on it.

## Sources

1. Upload builds: https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds
2. App Store Connect API keys (team: Account Holder or Admin; individual: any user, one each):
   https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api and
   https://developer.apple.com/documentation/appstoreconnectapi/creating-api-keys-for-app-store-connect-api
3. Version and build numbers (TN2420): https://developer.apple.com/library/archive/technotes/tn2420/_index.html
4. Cloud signing needs an Admin key: https://developer.apple.com/forums/thread/690676 and
   https://developer.apple.com/forums/thread/698117
5. Roles and cloud-managed certificates: https://developer.apple.com/help/account/access/roles
6. TestFlight overview: https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview
7. Create a private key (APNs): https://developer.apple.com/help/account/keys/create-a-private-key
8. Team-scoped APNs keys:
   https://developer.apple.com/documentation/usernotifications/establishing-a-token-based-connection-to-apns
9. Add a new app: https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app
10. ITMS-90186 with ITMS-90062 on a closed train: https://github.com/fastlane/fastlane/issues/20807
11. App Store lookup (public): https://itunes.apple.com/lookup?bundleId=wtf.zayd.hermesmobile
