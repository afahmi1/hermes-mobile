# Notifications

Prometheus can tell you when a reply is ready, a turn fails, a long task finishes, or Hermes needs approval or an answer. This includes work started from the phone, desktop, CLI or cron. Each phone has its own category preferences in Settings > Notifications.

## Delivery

With an APNs key configured, the bridge records each event in its durable `push_events` queue before attempting delivery. Transient failures can be retried until the event expires. APNs delivers to a suspended phone. Notification previews include the chat title and the first line of the reply, error or question. Approvals and questions use the time-sensitive interruption level. Badges count unread chats.

Without an owner key, the bridge defaults to `https://push.zayd.wtf`. The App Store app signs a challenge received on its own APNs token and gives its gateway a device-bound send credential. The gateway encrypts the preview for the phone. Apple delivers a generic alert if the notification extension cannot decrypt it. Run `--doctor` to check relay health or set `HERMES_MOBILE_PUSH_RELAY=off` to opt out. A custom HTTPS origin requires an app built for that same relay.

A queue receipt means the relay has taken the message. The bridge requests the result again until Apple accepts it or the delivery window ends. Approvals and questions use a separate queue. Within an ordinary batch the relay can deliver to four different devices at once. It processes each device’s jobs in batch order. Relay errors, including exhausted quotas, make the notification available in the gateway’s in-app feed. Approval and question fallbacks stay there for seven days and retain their chat destination. A notification can arrive by both paths if Apple accepts it after a fallback. [Capacity and limits](../Relay/README.md#capacity)

For phones without a usable remote registration, the bridge keeps events in a local feed for two minutes. The app polls with its `local_after` cursor and posts local notifications for eligible `local_events`. This works while the phone app is active or iOS still gives it background execution time. A suspended app can miss events that expire before it next polls. When the bridge handles delivery through APNs or the local feed, the app skips duplicate notifications from the chat stream.

The current app registers with `client_filters` enabled. The bridge checks category preferences and the phone decides at presentation time whether the chat is on screen. Older clients rely on the bridge’s visibility lease, renewed every four seconds while the chat is visible and expiring after ten seconds without renewal.

A reply or task update that follows a notification for the same chat within 90 seconds can arrive quietly in Notification Center. Replies to a new request, failures, approvals and questions can still alert. Hermes silence markers such as `[SILENT]` and `NO_REPLY` suppress an otherwise empty reply. Tapping a notification opens its chat. Reading a chat clears its delivered notifications.

## Recognizing a finished turn

The bridge watches the bot’s session database as well as turns sent by the phone. While a turn holds its session lease, a final-looking row may be intermediate. When the lease ends, the watcher can announce the final assistant text. For quick turns that never acquire a visible lease, it waits for a short quiet period. It saves pending message IDs and its cursor so it can resume after a restart.

When background work reports completion, the watcher looks for the assistant’s follow-up. If none arrives within two minutes, it can announce the result itself. Hidden, archived and delegated child chats are excluded. Alerts for a conversation share a notification thread across compression segments.

## Inspect delivery

Run `python3 Bridge/hermes_mobile_bridge.py --push-log` on the gateway to inspect its push journal. The journal records bridge delivery decisions. Whether iOS displayed a banner also depends on the chat in view, notification permissions, Focus and the phone’s notification settings.

## Live Activity

A turn started from the phone also shows as a Live Activity on the Lock Screen and in the Dynamic Island, with Deny
and Allow once for a pending approval. A bridge with its own APNs key keeps it current while the app is suspended;
the push relay does not carry these updates. [Live Activity, widget and Shortcuts](system-surfaces.md)
