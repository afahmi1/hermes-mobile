# App Store privacy answers for the relay release

The App Store build uses the hosted notification relay when a paired bridge has no owner key and the user enables notifications.

| Data | Purpose and handling |
| --- | --- |
| Performance data | Optional scroll diagnostics go to the user’s gateway. Disclosed as Performance Data, unlinked, for App Functionality. |
| Device identifier | App functionality, notification routing. The relay processes an APNs token and stores an encrypted copy and routing identifiers while the gateway registration is active. Disclosed as Device ID, linked, for App Functionality. |
| Messages and other user content | The gateway encrypts the preview, actions and chat destination. Only the phone holds the decryption key. Queues temporarily hold ciphertext. |
| Network and delivery metadata | Cloudflare processes IP addresses for registration and request rate limits. The relay processes urgency, size, delivery timing and APNs responses. |
| Tracking, advertising and analytics | The relay uses none of these. |

Payload logging is disabled. APNs acceptance receipts contain an opaque message identifier and status. The relay schedules their deletion after 24 hours.

[App privacy details](https://developer.apple.com/app-store/app-privacy-details/)
