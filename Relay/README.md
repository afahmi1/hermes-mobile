# Prometheus push relay

The Worker fixes the APNs topic to the App Store bundle. A phone starts registration with a random nonce and a gateway-specific scope, then signs a silent APNs challenge matching that nonce with its ephemeral P-256 registration key. The confirmation returns separate send and revoke credentials. Only the send credential and public encryption key go to the paired bridge. Only the phone accepts the challenge matching its current registration attempt. A silent challenge can be delayed or dropped by iOS. Until registration succeeds, the bridge must keep local notifications available.

The Worker uses a Durable Object per environment and token hash. The stored APNs destination is encrypted under a separate AES key. The two queues contain ciphertext, a hashed registration identifier and expiry. Queued deliveries check registration again, expire after ten minutes and retry transient Apple errors. A generic alert remains readable if the phone has restarted and its Keychain is still locked. Approval and question events use the urgent queue.

## Local verification

From the repository root, run:

    node --test Relay/tests/relay.test.mjs
    python3 Relay/tests/roundtrip.py
    python3 Relay/tests/wrangler_e2e.py

The Python checks use cryptography. The cross-language fixture requires Swift with CryptoKit. The local integration check requires Wrangler 4 and starts two local Workers using temporary signing material. It seals a preview with the Python bridge code and decrypts the exact bytes received by the APNs stub with the Swift extension code. The test stub is absent from the production configuration.

## First deployment checklist

1. Obtain Zayd’s approval for the first Cloudflare deployment. Confirm the production hostname, team, bundle, billing and queue availability.
2. Create the normal and urgent queues named in wrangler.jsonc. Set Worker secrets APNS_KEY (PEM), APNS_KEY_ID and ROUTING_KEY (32 random bytes, base64). Keep signing and routing secrets out of source control, builds, logs and gateway installs. Rotating ROUTING_KEY requires coordinated migration or fresh device registration.
3. Verify Worker request and payload logging are disabled, configure aggregate delivery and queue alerts, and review provider retention. Check the App Store privacy answers and export compliance.
4. Deploy the Worker with the production configuration. Check /health. Configure the same hostname in PROMETHEUS_RELAY_HOST for the app and the HTTPS relay URL for the bridge. Set the hosted URL default only after the real endpoint is verified.
5. Register a sandbox iPhone, then a distribution-signed phone with production APNs. Verify challenge completion, killed-app delivery, decrypted title and body, threaded tap routing, quick reply, approval, question, quiet notifications and locked-device fallback. Check token replacement and sign-out with queued work.
6. Exercise a gateway with its own push key, one using the relay, one opted out and an earlier app version. Check available local fallback on each path. Review aggregate queue failures and backoff before rollout.
7. Obtain separate authorization for TestFlight and App Store actions. To roll back relay adoption, disable the bridge relay configuration and keep devices on local feed or owner delivery.
