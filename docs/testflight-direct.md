# Ship Prometheus to TestFlight from this Mac

One command takes a git ref to a build in TestFlight on your phone:

```
hm-testflight ship            # origin/main, the default profile
hm-testflight ship --profile own feat/x
```

It fetches, exports exactly that commit to a scratch folder, archives Release, checks all four bundles, signs
for App Store Connect, checks the IPA, uploads, waits for processing, adds the build to your internal group and
sets What to Test from the commit subjects. It never submits anything for App Review and never attaches a
build to a store version.

Other commands: `hm-testflight check` (read-only preflight), `bootstrap` (one-time setup), `status`,
`key-add` (files a downloaded key).
`ship --dry-run` prints every command and changes nothing. `ship --no-upload` stops after the archive checks.
`ship --unsigned` needs no key: it builds an unsigned archive and checks the four bundles' IDs and build number.

Two profiles, same script:

- `zayd` (recommended): Zayd's App Store app `wtf.zayd.hermesmobile`, the Prometheus already on your phone.
  Same icon, same sign-in, the push relay and the store listing keep working.
- `own` (fallback): your own app `local.abduel.HermesMobile` on your team. Fully independent of Zayd.

## Recommended: Zayd's app

1. Accept Zayd's App Store Connect invite (the email from Apple).
2. Send Zayd this:

   > Can you set my App Store Connect role to Developer, then make one Team API key with Admin access
   > (Users and Access > Integrations > App Store Connect API > Team Keys > +) and send me the .p8 file,
   > its Key ID and the Issuer ID privately, so I can upload Prometheus builds to TestFlight myself?

   He sends the file by AirDrop or a password manager, not chat. Apple lets him download it once. He can
   revoke it any time on the same page.
3. Save the key: `hm-testflight key-add ~/Downloads/AuthKey_<KEYID>.p8 --issuer <issuer-id>`. It moves the
   file into `~/.appstoreconnect/private_keys` (mode 600) and writes the key ID, path and issuer ID into
   `~/.config/hm-testflight/config.env`. It never copies or prints the key.
4. In that config set `ZAYD_GROUP`: an internal TestFlight group you are in. `check` lists the names once the
   key works.
5. `hm-testflight check`, then `hm-testflight bootstrap`, then `hm-testflight ship`.

`bootstrap` on this profile only prints what it would change on Zayd's team (the `.widgets` App ID, its App
Groups capability, a tester group). Add `--yes` once he agrees. `ship` on this profile also stops before the
archive while an App ID or capability is missing, because Xcode would register it on Zayd's team; it goes ahead
with `--yes`. The first signed archive assigns the App Group `group.wtf.zayd.hermesmobile` and creates
profiles and an Apple Development certificate through the key. Nothing is deleted or revoked.

**Why that role and that key.** Account Holder, Admin, App Manager and Developer can all upload builds [1].
Signing on a headless Mac is the hard part. Xcode 27's command line cannot use the account signed in to Xcode
("No Accounts", from any terminal), so the script signs with an API key. Exporting for App Store Connect
signs with Zayd's cloud-managed distribution certificate. A key with the Developer or App Manager role fails
there with "Cloud signing permission error"; only an Admin key works, and Apple offers no way to give a key
the cloud certificate permission [4][5]. `xcodebuild` also requires an issuer ID, which only team keys have
(`xcodebuild -help`). Only an Account Holder or Admin can create team keys [2], so Zayd makes it once.
Your own user role only needs to make you an internal tester: Developer is enough [6].

**Build numbers on this profile** are shared with Zayd. The script takes one above everything used:
`CURRENT_PROJECT_VERSION` on `origin/main` and every `origin/zayd/*` tip, every `build-N` tag, the highest
build App Store Connect holds, and your last ship. It passes the number in a scratch `Signing.xcconfig`, so
nothing is committed. After an upload it tags `build-N` locally and prints two follow-ups: push the tag, and a
PR that sets `CURRENT_PROJECT_VERSION = N` in `Base.xcconfig`. That keeps Zayd's convention (bump plus tag)
and his next upload starts above yours. To remove the race fully, push the tag before archiving: a tag push
is refused when the tag already exists, so it works as a lock. The script does not push.

## Fallback: your own app

One-time steps only you can do, in the order that needs the fewest trips:

1. App Store Connect > Users and Access > Integrations > App Store Connect API > Request Access. Apple reviews
   this case by case [2]. Do steps 2 and 3 while you wait.
2. APNs key: Certificates, Identifiers & Profiles > Keys > + > name it, tick Apple Push Notification service
   (APNs) > Configure > Production, Team Scoped > Continue > Register > Download [7][8]. Bridge settings
   (names only): `HERMES_MOBILE_APNS_KEY_PATH`, `HERMES_MOBILE_APNS_KEY_ID`, `HERMES_MOBILE_APNS_TEAM_ID`,
   `HERMES_MOBILE_APNS_TOPIC` (`local.abduel.HermesMobile`), then `Bridge/install.sh` and the doctor.
3. App record: Apps > + > New App [9]. Platform iOS. Name: a free one ("Prometheus" is taken). Bundle ID
   `local.abduel.HermesMobile` (already registered by your sideload builds; if the menu lacks it, add it under
   Identifiers > + > App IDs). SKU: anything unique, for example `hermesmobile-abduel`. Full Access.
4. Once API access is approved: Integrations > App Store Connect API > Team Keys > Generate API Key, Access
   Admin (cloud signing needs it, as above). Download it once; note the Key ID and the Issuer ID.
5. `hm-testflight key-add ~/Downloads/AuthKey_<KEYID>.p8 --issuer <issuer-id> --profile own`, then
   `hm-testflight check --profile own`, `bootstrap --profile own` and `ship --profile own`.

Build numbers here are `<repo build> * 1000 + n` (92001, 92002, then 93001 when main reaches 93): unique,
always rising, no commit, and still a plain integer for the app's What's New code.

What does not work on this path:

- It is a second app: its own icon, name and sign-in on the phone.
- The push relay signs only for Zayd's bundle, so own builds leave it out. Push comes only from the bridge
  with your APNs key. The bridge uses an owner key for every phone when one is set, so while it holds your key,
  Zayd's app on the same phone gets no relay push.
- No App Store listing, and TestFlight builds expire after 90 days [6].

## Review rules

Internal testers (App Store Connect users on the team, up to 100) need no TestFlight App Review: a build is
ready once processing ends. External groups send the first build of a version to TestFlight App Review [6].
The script uses an internal group only.

## The version train

1.1.0 (92) is waiting for App Review. Uploads of 1.1.0 with a higher build still work while it is pending:
they go to TestFlight and leave the submission alone. Once 1.1.0 is approved the train closes. Uploads of 1.1.0
then fail with ITMS-90186 and ITMS-90062, whatever the build number, and `MARKETING_VERSION` must rise [3][10].
`check` and `ship` read the App Store versions first and stop with that message. For a TestFlight-only build,
`ship --marketing-version 1.1.1` works without a commit; the real fix is a PR to `Base.xcconfig`.

## Trouble

- **"No Accounts" from xcodebuild**: the key flags were not used. Run `check`; the key ID, issuer ID or file
  is missing.
- **Locked Mac**: codesign fails with `errSecInternalComponent`. `ship` refuses to start while the screen is
  locked and keeps the Mac awake until it ends.
- **Build number already used** (ITMS-90189): someone uploaded in between. Run `ship` again; it asks App Store
  Connect for the highest number first.
- **Version closed** (ITMS-90186): see the version train above.
- **Cloud signing permission error**: the key is not Admin. Make a new key; a key's role cannot change [2].
- **First signed archive on a team**: Xcode creates a development certificate and profiles through the key.
  That needs a registered device on the team. A one-off "unable to read input file ... mobileprovision" is
  retried once automatically.
- **Export compliance**: `Info.plist` sets `ITSAppUsesNonExemptEncryption` to NO, so builds do not wait on
  the encryption question.

## Sources

1. Upload builds: https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds
2. App Store Connect API keys (team: Account Holder or Admin; individual: any user, one each):
   https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api and
   https://developer.apple.com/documentation/appstoreconnectapi/creating-api-keys-for-app-store-connect-api
   (individual keys cannot use Provisioning endpoints, Sales and Finance or notaryTool)
3. Version and build numbers (TN2420): https://developer.apple.com/library/archive/technotes/tn2420/_index.html
4. Cloud signing needs an Admin key: https://developer.apple.com/forums/thread/690676 and
   https://developer.apple.com/forums/thread/698117
5. Roles, Certificates, Identifiers & Profiles access and cloud-managed certificates (individual-enrollment
   teams cannot share them with invited users): https://developer.apple.com/help/account/access/roles and
   https://developer.apple.com/documentation/appstoreconnectapi/userrole
6. TestFlight overview: https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview
7. Create a private key (APNs): https://developer.apple.com/help/account/keys/create-a-private-key
8. Team-scoped and topic-specific APNs keys:
   https://developer.apple.com/documentation/usernotifications/establishing-a-token-based-connection-to-apns
9. Add a new app: https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app
10. ITMS-90186 with ITMS-90062 on a closed train: https://github.com/fastlane/fastlane/issues/20807
