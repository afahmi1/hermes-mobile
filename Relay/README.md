# Prometheus push relay

The Worker fixes the APNs topic to the App Store bundle. A phone starts registration with a random nonce and a gateway-specific scope, then signs a silent APNs challenge matching that nonce with its ephemeral P-256 registration key. The confirmation returns separate send and revoke credentials. Only the send credential and public encryption key go to the paired bridge. Only the phone accepts the challenge matching its current registration attempt. A silent challenge can be delayed or dropped by iOS. Until registration succeeds, the bridge must keep local notifications available.

The Worker uses a Durable Object per environment and token hash. The stored APNs destination is encrypted under a separate AES key. The two queues contain ciphertext, a hashed registration identifier and expiry. Queued deliveries check registration again, expire after ten minutes and retry transient Apple errors. A generic alert remains readable if the phone has restarted and its Keychain is still locked. Approval and question events use the urgent queue.

## Local verification

From the repository root, run:

    node --test Relay/tests/relay.test.mjs
    python3 Relay/tests/roundtrip.py
    python3 Relay/tests/wrangler_e2e.py

The Python checks use cryptography. The cross-language fixture requires Swift with CryptoKit. The local integration check requires Wrangler 4 and starts two local Workers using temporary signing material. It seals a preview with the Python bridge code and decrypts the exact bytes received by the APNs stub with the Swift extension code. The test stub is absent from the production configuration.

## Capacity

On Workers Free, the two queues share 10,000 operations per UTC day with the account’s other queues. A successful small notification takes three operations (write, read, delete). With no retries or competing traffic the ceiling is 3,333 notifications per day, equivalent to 333 active users at ten notifications each. The relay budgets 9,000 operations per UTC day, reserving the last 900 for urgent work. Each new notification reserves three operations and each scheduled retry reserves one more. With no retries this permits 2,700 ordinary notifications plus 300 urgent notifications, or up to 3,000 urgent notifications, equivalent to 300 active users at ten notifications each when the lane mix permits. The remaining 1,000 provider operations leave headroom for redelivery and UTC rollover. Each additional delivery attempt consumes a read. The urgent queue gives approvals and questions a separate consumer, but both queues draw from the same account allowance. [Cloudflare Queues pricing](https://developers.cloudflare.com/queues/platform/pricing/)

Each registered device can submit up to 300 ordinary and 100 urgent notifications per UTC day across all its bridge credentials. Once the shared urgent reserve is in use, a device can consume at most 30 of its 900 operations, including retries. A new submission over either limit returns HTTP 429 with `device_daily_limit` or `device_urgent_reserve_limit`. Reading a pending or completed receipt does not consume another send. The Worker limits each IP to 24 requests per minute and three registration attempts per minute before reading request bodies. A keyed signature binds each bearer credential to its device and purpose so invalid requests are rejected before device storage is accessed.

The Worker has 100,000 requests per day on Free. Registration, sending and checking receipts use requests. SQLite-backed Durable Objects have 100,000 requests, 13,000 GB-seconds, five million rows read and 100,000 rows written per day, with 5 GB of account-wide storage. Device registrations, admission limits, receipts and alarms draw from those allowances. Actual capacity depends on retries, registrations and the rest of the account’s traffic. [Worker limits](https://developers.cloudflare.com/workers/platform/limits/) · [Durable Object pricing](https://developers.cloudflare.com/durable-objects/platform/pricing/)

When the account exhausts its daily Worker request allowance, Cloudflare can reject requests before the relay runs until the quota resets at midnight UTC. The phone can still fetch its feed directly from the bridge. The bridge keeps the event in its own queue while delivery is pending. A relay rejection, transport failure or delayed acceptance makes a copy available in the in-app feed. Ordinary fallbacks last two minutes. Approvals and questions last seven days so the user can reopen the app and reach the chat. Apple acceptance does not confirm presentation on the phone.
