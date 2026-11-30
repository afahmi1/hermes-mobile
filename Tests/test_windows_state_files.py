"""State stores must open on Windows, whose `os` module has no O_NOFOLLOW.

Regression: bridge_pins.Pins used `os.O_NOFOLLOW` unconditionally. On Windows every chat-list request
(/m/sessions, /m/telegram, /m/desktop, /m/archived) adds pin counts, so the store's AttributeError reached the
catch-all and the phone showed "Can't load chats: The bridge could not handle this request." Schedules and
bot management had the same line. Simulate Windows on POSIX by removing the attribute for the test.
"""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import contextlib
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_manage
import bridge_pins
import bridge_schedule


@contextlib.contextmanager
def without_o_nofollow():
    if not hasattr(os, "O_NOFOLLOW"):
        yield
        return
    saved = os.O_NOFOLLOW
    del os.O_NOFOLLOW
    try:
        yield
    finally:
        os.O_NOFOLLOW = saved


class WindowsStateFilesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def test_stores_open_without_o_nofollow(self):
        for name, make in (("pins", bridge_pins.Pins), ("schedule", bridge_schedule.Schedule),
                           ("manage", bridge_manage.Manage)):
            with self.subTest(store=name), without_o_nofollow():
                self.assertFalse(hasattr(os, "O_NOFOLLOW"))
                make(Path(self.tmp.name) / name)

    def test_pin_counts_work_without_o_nofollow(self):
        # The exact chat-list path: session_page(...) -> with_pin_counts(page, pin_store()).
        with without_o_nofollow():
            pins = bridge_pins.Pins(self.tmp.name)
            pins.add("default", "s1", 1, "user", "Pinned message", 1.0)
            page = bridge_pins.with_pin_counts({"data": [{"id": "s1", "profile": "default"}]}, pins)
        self.assertEqual(page["data"], [{"id": "s1", "profile": "default", "pin_count": 1}])


if __name__ == "__main__":
    unittest.main()
