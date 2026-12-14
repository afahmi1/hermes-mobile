# Flaky teardown in test_schedule under heavy load (2026-12-14)

`test_schedule.ScheduleEndpoint.test_new_chat_schedules_lists_and_cancels_without_sending` sometimes errors in teardown with `OSError: [Errno 66] Directory not empty: .../devices`. Something is still writing into the temporary STATE_DIR's `devices/` folder when the TemporaryDirectory is removed.

Evidence:
- Seen once in the full suite on main at 041a145 plus the polish merge (1,061 tests, 1 error), while five agents' builds kept the load average around 600 to 900.
- The review-fix agent saw the same test fail on unchanged main under the same load.
- It passes 15 of 15 when run alone, and the full suite passed (1,050 OK) on build 92.
- The new Live Activity bridge code does not write under `devices/`.

Likely cause: `_devices()` is an `lru_cache` keyed by directory, so a `Devices` registry (sqlite in `devices/`) from this test, or work an earlier test started, outlives the patch. Fix idea: clear `hermes_mobile_bridge._devices.cache_clear()` in the test's cleanup and make sure nothing the route starts is still running before the directory goes. Confirm by stressing it (`stress-ng` or parallel suites) before and after.
