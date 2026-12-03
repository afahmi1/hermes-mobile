# Windows chat-list failures

On November 30, 2026, a Windows gateway could read chat rows, then failed while adding pinned-message counts. The phone received a server error for Inbox, Telegram, Desktop, and Archived. The installed traceback ended at `Pins.__init__` with `AttributeError: module 'os' has no attribute 'O_NOFOLLOW'`. The schedule and bot-management databases opened their files with the same flag.

The bridge now requests the flag on systems that provide it. On Windows these files use the permissions inherited from the bridge's per-user state directory.

Testing the fix in fresh Windows processes also exposed an intermittent partial Inbox. During parallel profile reads, the Hermes storage reader imported `utils.files` and raised `KeyError: 'utils'` for one profile. The page still had rows and returned HTTP 200. The Windows bridge now loads the config reader before serving requests when native Inbox reads are available. Older runtimes can still use their existing reader if that import is unavailable.

## Reproducing the checks

Run `python test_windows_state_files.py` from `Tests` with Hermes's Python. The test opens all three databases in temporary storage, writes a pin, and checks that the chat row reports one pin. On POSIX the test temporarily removes the flag. The same test runs directly on Windows.

For the HTTP check, use the Windows bridge's installed Python and Hermes home. Give each test process its own temporary `HERMES_MOBILE_STATE_DIR`, set `HERMES_MOBILE_AUTO_KEYS=0`, and serve the patched bridge handler on an ephemeral loopback port. Authenticate with a device token issued in that temporary state. Start each run in a fresh interpreter so the storage reader begins with an empty import cache.

| Request | HTTP status | Rows returned | Profile errors |
| --- | ---: | ---: | ---: |
| `GET /m/sessions?limit=16&view=compact&exclude=cron,oneshot,subagent,tool` | 200 | 16 | 0 |
| `GET /m/telegram?limit=16&view=compact` | 200 | 16 | 0 |
| `GET /m/desktop?limit=16&view=compact` | 200 | 6 | 0 |
| `GET /m/archived?limit=16&view=compact` | 200 | 11 | 0 |

Three consecutive cold starts returned these results with the patched copy of that gateway's installed release. Row counts depend on chat history. Check both the HTTP status and the response's `errors` object.

## Installed on the Windows gateway

On November 30, 2026, the live gateway reported zero active work before the repair. The four patched modules were applied to the installed release and only the phone bridge was restarted. The listening process changed, the installed files matched the tested patch, and all four authenticated requests returned the counts above with zero profile errors. The temporary test grant was revoked after the requests. A second computer on the tailnet also received HTTP 200 from `/m/ping` at the address the phone uses.

The original four files are in `%LOCALAPPDATA%\HermesMobileBackups\prometheus-chat-fix-113ce34cb542` on that computer.
