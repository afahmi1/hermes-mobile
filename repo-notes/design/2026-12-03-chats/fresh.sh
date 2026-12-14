#!/bin/bash
# fresh.sh <args>: clear the inbox cache, then relaunch, so empty and error states show their first-load form.
S=$(cd "$(dirname "$0")" && pwd); U=$(cat "$S/sim.udid")
xcrun simctl terminate $U wtf.zayd.hermesmobile 2>/dev/null
D=$(xcrun simctl get_app_container $U wtf.zayd.hermesmobile data) && rm -rf "$D/Library/Caches/HermesInbox"
exec "$S/relaunch.sh" "$@"
