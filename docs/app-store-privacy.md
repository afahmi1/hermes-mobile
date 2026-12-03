# App Store privacy answers for the relay release

Review these draft answers before submitting the first build with the hosted relay enabled.

| Data | Purpose and handling |
| --- | --- |
| Device identifier | App functionality, notification routing. The relay processes an APNs token and stores an encrypted copy and routing identifiers while the gateway registration is active. Treat the identifier as linked to the device. |
| Messages and other user content | The gateway encrypts the preview, actions and chat destination. Only the phone holds the decryption key. Queues temporarily hold ciphertext. |
| Network and delivery metadata | Cloudflare processes IP addresses for registration rate limits. The relay processes urgency, size, delivery timing and APNs responses. |
| Tracking, advertising and analytics | The relay uses none of these. |

Check the production Cloudflare logging and retention settings against these answers before changing the App Store Connect questionnaire. Review the app’s encryption export answers alongside the new CryptoKit use.

Use Apple’s current definitions when completing the submission. [App privacy details](https://developer.apple.com/app-store/app-privacy-details/)
