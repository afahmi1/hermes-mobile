"""Successful high-frequency polls stay out of the bridge log; errors and everything else stay in."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "Bridge"))
import hermes_mobile_bridge as bridge  # noqa: E402


class QuietPollTests(unittest.TestCase):
    def test_polls_are_quiet(self):
        for path in ("/m/health", "/m/status", "/m/turns", "/m/push/presence",
                     "/m/chat/default/local-abc/queue", "/m/runtime/default/abc123"):
            self.assertTrue(bridge.QUIET_POLL.match(path), path)

    def test_everything_else_is_logged(self):
        for path in ("/m/send", "/m/push/token", "/m/sessions?limit=16", "/m/chat/default/x/queue/extra",
                     "/m/healthz", "/m/p/default/api/sessions/x/messages", "/m/uploads/abc"):
            self.assertFalse(bridge.QUIET_POLL.match(path), path)

    def test_errors_on_quiet_paths_are_still_logged(self):
        lines = []

        class Fake(bridge.H):
            def __init__(self, path):
                self.path, self.requestline = path, "GET %s HTTP/1.1" % path
                self.client_address = ("127.0.0.1", 0)

            def log_message(self, fmt, *args):
                lines.append(fmt % args)

        Fake("/m/health").log_request(200)
        Fake("/m/health").log_request(500)
        Fake("/m/send").log_request(200)
        self.assertEqual(len(lines), 2)
        self.assertIn("500", lines[0])
        self.assertIn("/m/send", lines[1])


if __name__ == "__main__":
    unittest.main()
