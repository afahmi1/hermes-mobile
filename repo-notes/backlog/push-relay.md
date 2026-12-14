# Prometheus push relay: notifications for every App Store user, not just the developer's own Mac

## Problem
Prometheus's iOS app is published under Zayd's Apple team (bundle wtf.zayd.hermesmobile, team 9H224CYHBX). APNs only accepts pushes for that topic signed with that team's key. Today the bridge on each user's computer signs APNs requests itself, so only bridges holding Zayd's .p8 can push. Every other App Store user gets notifications only while the app is open or just backgrounded (local feed). Abdu just asked for the private key to make his own Mac push; that does not scale and must not become the answer for users.

## Fix: a tiny hosted relay (the standard pattern; T3 Code does exactly this)
Study T3 Code's relay (MIT, pingdotgg/t3code @ 10c7b0120): infra/relay (ApnsClient.ts, apnsJwt.ts, ApnsDeliveryQueue.ts, docs/operations/05_relay-observability.md). Local copies: ~/.hermes/cache/scratch/t3code-relay/. Port the ideas.

Build `Relay/` in Prometheus as a Cloudflare Worker (Zayd's Cloudflare account is logged in via wrangler on this Mac; Workers fetch to api.push.apple.com works in production over HTTP/2 with JWT token auth; local workerd lacks HTTP/2, so test APNs locally with a stub and verify the real path only after deploy). Reference: codakuma.com/pushy, github.com/FiveSheepCo/cloudflare-apns2.

Design requirements:
1. **Only the relay holds the APNs key** (Worker secret). Bridges never need it. Keep the existing direct-APNs path for bridges that already have a key (owner mode), and use the relay otherwise.
2. **End-to-end encrypted content.** The relay must never see chat text. The app generates a per-device key pair (Keychain), registers its public key with the bridge; the bridge encrypts title/body; the relay forwards an APNs alert with `mutable-content: 1` and a generic fallback ("New activity in Prometheus"); a Notification Service Extension decrypts and shows the real title/body (also handle thread-id, category for quick reply/approvals, interruption level). Fallback text must be acceptable if decryption fails.
3. **No open relay.** Device registration: the app asks the relay for a per-device relay credential bound to its APNs token (use App Attest if cheap, otherwise a signed registration with rate limits), hands that credential to its bridge; the bridge can only push to devices that registered with it. Per-device and per-credential rate limits, payload size caps, revocation when the app signs out or APNs returns 410/BadDeviceToken. Store only token hashes/IDs needed to route; no chat content, no logs of payloads.
4. **Reliability**: queue + retry with backoff on 429/5xx (Cloudflare Queues or Durable Objects), separate priority lane for approvals/questions, sandbox vs production by the app's reported environment.
5. **Bridge changes**: `HERMES_MOBILE_PUSH_RELAY` (default the hosted URL once deployed, opt-out allowed), feature-flagged in capabilities so old apps keep working; doctor reports relay status. Must coexist with the release thread mcp:3a190b05-7792-4bc6-90f7-040c1dc77cc8 (branch zayd/review-fixes-87, which reworks bridge_push retries). Base this branch on that thread's branch once it merges to main; until then work on the Relay/ and app NSE parts and rebase before touching bridge_push.py.
6. Privacy: update PRIVACY.md and the App Store privacy answers notes (relay sees device token + encrypted blob only). No em dashes.

## Proof
Unit tests (Worker: JWT signing, auth, rate limits, 410 cleanup with a stubbed APNs; bridge: encryption + relay client; Swift: NSE decrypt round-trip with fixtures). A wrangler dev end-to-end with a stub APNs. Do NOT deploy to Cloudflare, upload to TestFlight or submit to the App Store from this thread: stop with everything merged-ready on a PR and a deploy checklist, and report. Zayd gives the go for the first deploy.
