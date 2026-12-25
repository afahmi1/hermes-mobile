# Security notes

What can reach the bridge, who can do what, where the secrets are, and what to check before changing any of it. Setup steps are in [setup.md](setup.md) and pairing commands are in [device-access.md](device-access.md).

This repository is public. Don't put a real tailnet name, address, login, token or key in code, docs, tests, screenshots or issues.

## What can reach the bridge

- The bridge listens on `127.0.0.1:9131`. `HERMES_MOBILE_BIND` can change the address, and there is no normal reason to.
- Phones reach it through `tailscale serve`, which gives it an HTTPS address on your own tailnet. Don't use Tailscale Funnel or forward the port. Either would put the bridge on the internet.
- Without signing in, a caller gets only `/m/ping`, `/m/login` and `/m/pair`. The `/m/local/autoprojects/...` routes take a signed request from the same computer. Everything else needs a valid device token.
- Any program running as you on the bridge computer can read the signing secret, so the bridge does not protect you from malware on that computer.

## Who can do what

| Who | How they sign in | What they can do |
|---|---|---|
| Paired phone | Pairing code | Chat, queue work and approve tool requests |
| Password sign-in | Dashboard username and password | The same, unless every owner condition below is met |
| Owner | Password, through Tailscale Serve, from the configured login | Also manage add-ons and devices, and restart Hermes |

**Pair only phones you trust.** A paired phone can ask Hermes to do things on your computer and approve the request itself.

A password sign-in becomes an owner sign-in only when all of these are true. If any is missing, it gets an ordinary token.

- `HERMES_MOBILE_OWNER_MANAGED=1` and `HERMES_MOBILE_OWNER_LOGIN` are set.
- `HERMES_MOBILE_TRUST_TAILSCALE_SERVE=1` is set, and the bridge listens on loopback only.
- The request came from loopback with exactly one `Tailscale-User-Login` header that matches the owner, and no Funnel marker.

A pairing code never grants owner access.

## Limits already in place

- Pairing codes work once and expire in five minutes. The bridge stores only a digest of each code.
- Device tokens are signed, last 180 days and can be revoked one at a time. Revoking a phone closes its live streams. A turn that has already started keeps running.
- Five wrong passwords lock that Tailscale identity out for a minute. The bridge checks one password at a time.
- Five wrong owner PINs lock the PIN for five minutes, and longer after repeated lockouts, up to an hour.

## Where the secrets are

| Secret | Where it lives |
|---|---|
| Token signing secret | `$HERMES_HOME/mobile/secret` |
| Paired devices and push tokens | `$HERMES_HOME/mobile/devices/devices.sqlite3`, readable only by you on macOS and Linux |
| Owner PIN (salted hash) | `$HERMES_HOME/mobile/owner/` |
| Dashboard password | `$HERMES_HOME/config.yaml` or `$HERMES_HOME/.env`. Prefer `password_hash` over a plain `password`. |
| Your own Apple push key, if you use one | The path in `HERMES_MOBILE_APNS_KEY_PATH`, outside this repository |
| Phone sign-in token | iOS Keychain |
| Push relay keys (`AUTH_KEY`, `ROUTING_KEY`, `APNS_KEY`) | Worker secrets, never `wrangler.jsonc` |

`.gitignore` already covers `.env`, `*.p8`, `*.p12`, `.dev.vars*` and `.asc/`.

If a phone is lost, revoke it with `--revoke-device`. If the signing secret may have leaked, treat every paired phone as exposed: replace the secret, restart the bridge and pair every phone again.

## Before you change any of this

- A new route goes after the sign-in check in `route()` unless there is a written reason for it not to. Owner-only actions also check `owner_ok()`.
- If a check can't be completed, refuse the request.
- Compare secrets with `hmac.compare_digest`. Never log a token, password, code or PIN.
- Run the tests that cover the part you touched, then the full suite from [testing.md](testing.md):

  ```bash
  source Bridge/hermes-python.sh && hermes_python
  (cd Tests && "$PY" -m unittest test_device_grants test_owner_pin test_workspace_owner_mode test_push_relay)
  node --test Relay/tests/relay.test.mjs
  ```

- Read the diff once more for addresses, logins and keys before you push.

## Reporting a problem

Don't open a public issue for a security problem. Contact a maintainer privately first.
