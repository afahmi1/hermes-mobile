# Live Activity, widget and Shortcuts

Prometheus shows a running turn on the Lock Screen and in the Dynamic Island, keeps a widget with the gateway's status
and recent chats, and offers Shortcuts and Siri actions. All three live in the `Widgets` app extension
(`App/Widgets`) and read data the app writes; the shared types are in `App/AgentShared`.

## Live Activity

When a turn starts while the app is open, the app starts a Live Activity for that chat (`AgentActivities.swift`). It
shows the chat title, the bot, what the turn is doing (Thinking, the tool and the command it is running, Sending,
Reconnecting), the elapsed time and its state: working, needs approval, has a question, done, failed or stopped. The
state is always a symbol and a word as well as a color. Gold marks "waiting on you"; success and danger mark the
outcome.

- **Updates.** While the app runs, including the background time it asks for when you leave mid-turn, it updates the
  activity from the chat's own state. Steps are coalesced to one every 1.5 seconds; a phase change shows at once.
- **While suspended.** A bridge with its own APNs key keeps the activity current (see below). Without one the
  activity shows "Not updated" after ten minutes without news, and the reply notification still arrives.
- **The end.** The outcome ends the activity. It stays on the Lock Screen until you open that chat; a turn that
  finishes while you are reading the chat ends it immediately. Activities left by an earlier launch end at the next
  launch with "Open the chat to check".
- **Approvals.** A pending approval shows Deny and Allow once (Allow once only when Hermes offers it).
  `AnswerApprovalIntent` uses `authenticationPolicy = .requiresAuthentication`: iOS asks for Face ID, Touch ID or the
  passcode before it runs, because an approval runs a command on your computer. It answers through the open chat
  when that chat holds the same request, otherwise directly on the bridge of the same gateway. An approval from
  another gateway is refused.
- **Privacy.** The chat title and the step's detail are marked `privacySensitive`. A question's text never appears
  on the Lock Screen; it only says Hermes has a question.
- **Sample Mode.** Activities run on the fixtures and never request a push token, so nothing about the sample leaves
  the phone.

### Updates from the bridge

The bridge sends `liveactivity` pushes when it has its own APNs key (`HERMES_MOBILE_APNS_KEY_PATH`, `_KEY_ID`,
`_TEAM_ID`; see [notifications](notifications.md)). It then lists `live_activity_v1` in `/m/capabilities`, and the app
starts activities with `pushType: .token` and posts each activity's token to `POST /m/push/activity`
(`{token, activity, environment, topic, profile, session}`). `Bridge/bridge_live_activity.py` follows the turn's
events on the hook thread (never the turn loop): tool steps, approvals and questions, and the outcome, which sends
`event: end` and forgets the token. Routine steps go at most every five seconds at priority 5; phase changes go at
once at priority 10. Tokens are kept in memory for at most eight hours, are dropped when APNs answers
`BadDeviceToken`, `Unregistered` or `ExpiredToken`, and are forgotten when the device is revoked or clears its push
token. A bridge restart forgets them; the activity then goes stale as it would without a key.

The content state is `AgentActivityAttributes.ContentState`. ActivityKit decodes dates with Foundation's default
strategy, so the bridge sends seconds since 2001-01-01, not Unix time. `Tests/fixtures/live-activity-content-state.json`
pins the shape: the Python suite produces it and the Swift suite decodes it.

**The push relay does not carry Live Activity updates.** What would be needed:

1. A relay route that sends with `apns-push-type: liveactivity` to the topic `wtf.zayd.hermesmobile.push-type.liveactivity`.
   `Relay/apns.mjs` fixes the push type to `alert` or `background` and the topic to the bundle ID.
2. A decision on privacy. Relay payloads are sealed for the notification extension, but a Live Activity update has no
   extension: iOS reads `content-state` as sent. The relay would see the chat title and the step in the clear, or the
   bridge would have to send a redacted state (phase and step kind only), with the title kept from the activity's
   start.
3. A per-activity registration with the relay, like the device registration, so the bridge never holds the raw token.
4. Budget. Each update is a queued delivery; the relay's daily operation budget (Relay/README.md) would need a
   separate, lower lane for Live Activity steps.

## Widget

The widget (`StatusWidget`) shows the gateway's state the way the connection badge reads it (online, degraded,
starting, gateway down, unreachable, sign in again), how many chats are active and the most recent chats, waiting
and working ones first. Rows open the chat; the compose button opens a new chat. Sizes: small, medium and large on
the Home Screen; rectangular, circular and inline on the Lock Screen.

The app writes `widget.json` to the App Group folder (`group.$(HERMES_BUNDLE_ID)`) when it leaves the foreground,
when the gateway's health or sign-in changes and when a turn starts or ends, and reloads the widget only when
something shown changed. The widget never makes a network request. In Sample Mode the snapshot is marked as a sample
and the widget names the gateway "Sample"; it stays on the phone like everything else in Sample Mode.

## Shortcuts, Siri and Control Center

| Action | What it does |
| --- | --- |
| Ask Hermes | Asks what to send, then opens a new chat with those words in the composer. Nothing is sent until you tap Send, so the composer's own checks apply. |
| Open Hermes Chat | Opens one of the recent chats the widget lists. |
| Check Hermes Status | Answers without opening the app: one health check of the signed-in gateway (the same request the app makes every 15 seconds), or the last known state in Sample Mode or when signed out. |
| New Hermes Chat | Opens an empty composer. Also the Control Center, Lock Screen and Action Button control (iOS 18). |

Phrases include "Ask Hermes in Prometheus", "Check Hermes in Prometheus", "Open *chat* in Prometheus" and "New chat
in Prometheus". Every action opens the app through the same `prometheus://` links a tapped link uses
(`AppModel.open(_:)`).

## Building and shipping

The extension is the `Widgets` target in `App/project.yml` (bundle ID `$(HERMES_BUNDLE_ID).widgets`, automatic
signing, the same App Group as the Share extension). For a release build the developer portal needs, once:

1. An App ID `<bundle id>.widgets` with the App Groups capability, assigned the existing group
   `group.<bundle id>`.
2. No new capability on the app's own App ID: Live Activities need only `NSSupportsLiveActivities` in Info.plist, and
   Live Activity pushes use the existing Push Notifications capability and APNs key.
3. Xcode's automatic signing then creates the extension's profiles. With manual signing, a development and an App
   Store profile for `<bundle id>.widgets`.

## Verifying

```bash
HM_SWIFT_SUITE=AgentSurfaces bash Tests/run-swift.sh     # mapping, gateway reading, snapshot, links, speech
(cd Tests && "$PY" -m unittest test_live_activity)       # bridge pushes, after `source Bridge/hermes-python.sh && hermes_python`
```

On a simulator, `-HMDemo 1 -HMOpenChat default/demo-thermocline -HMDemoLive 1` starts a turn with a running tool;
add `-HMDemoApproval 1` for an approval and `-HMDemoFinishAfter N` to finish it. Lock the simulator to see the Lock
Screen presentation. Simulator screenshots do not include the Dynamic Island's own content.
