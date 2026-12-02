"""Scroll diagnostics: the phone's counts reach this Mac over real HTTP, are validated, and summarize per build."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import http.client
import json
import stat
import sys
import tempfile
import threading
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_diagnostics as diag
import hermes_mobile_bridge as bridge


def report(**over):
    base = {"v": 1, "version": "1.0.3", "build": "81", "os": "27.2", "model": "iPhone17,1", "visits": 4,
            "gestures": 50, "fights": 0, "jumps": 1, "restore": [30, 4, 1, 0],
            "moves": {"land": 6, "settle": 20, "restore": 35}, "hitch_ratio": 3.21}
    base.update(over)
    return base


class Validation(unittest.TestCase):
    def test_a_report_is_stored_without_extra_keys(self):
        out = diag.clean(report(chat="Plate J", text="secret"))
        self.assertNotIn("chat", out)
        self.assertNotIn("text", out)
        self.assertEqual({"land": 6, "settle": 20, "restore": 35}, out["moves"])

    def test_bad_reports_are_refused(self):
        for bad in (report(v=2), report(gestures=-1), report(gestures=True), report(moves={"teleport": 1}),
                    report(restore=[1, 2, 3]), report(model="x" * 80), report(version="1.0\n3"),
                    report(hitch_ratio="fast"), report(fights=10 ** 9), [], "report"):
            self.assertIsNone(diag.clean(bad), repr(bad)[:60])

    def test_summary_per_build_with_rates(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "d" / "scroll.jsonl"
            self.assertTrue(diag.store(path, report(build="80", jumps=6, restore=[10, 5, 4, 2]), "dev1abcdef", now=100))
            self.assertTrue(diag.store(path, report(), "dev1abcdef", now=200))
            self.assertTrue(diag.store(path, report(hitch_ratio=None), "dev1abcdef", now=300))
            self.assertFalse(diag.store(path, report(v=0), "dev1", now=400))
            self.assertEqual(0o600, stat.S_IMODE(path.stat().st_mode))
            rows = diag.summarize(diag.read(path))
            self.assertEqual(["1.0.3 (81)", "1.0.3 (80)"], [r["build"] for r in rows])
            newest, older = rows
            self.assertEqual((2, 100, 2, 3.21), (newest["reports"], newest["gestures"], newest["jumps"],
                                                  newest["hitch_ratio"]))
            self.assertEqual(2.0, newest["jumps_per_100_gestures"])
            self.assertEqual(12.0, older["jumps_per_100_gestures"])
            self.assertEqual(12.0, older["big_restores_per_100_gestures"])
            text = diag.render(rows)
            self.assertIn("unexplained jumps 2 (2.00 per 100 gestures)", text)
            self.assertIn("iOS scroll hitches: 3.21 ms/s", text)
            self.assertIn("No scroll diagnostics yet", diag.render([]))

    def test_the_file_stays_small(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(diag, "MAX_BYTES", 2000):
            path = Path(tmp) / "scroll.jsonl"
            for i in range(40):
                diag.store(path, report(visits=i), "dev1", now=i)
            self.assertLess(path.stat().st_size, 2600)
            self.assertEqual(39, diag.read(path)[-1]["visits"])


class HTTPDiagnostics(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="diag-"))).resolve()
        self.state = self.tmp / "mobile"
        self.state.mkdir(mode=0o700)
        self.enterContext(patch.object(bridge, "STATE_DIR", self.state))
        self.token = bridge.make_token("phone one")
        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), bridge.H)
        self.srv.daemon_threads = True
        threading.Thread(target=self.srv.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.addCleanup(self.srv.server_close)
        self.addCleanup(self.srv.shutdown)

    def req(self, method, path, body=None, token=None):
        c = http.client.HTTPConnection("127.0.0.1", self.srv.server_address[1], timeout=10)
        h = {"Authorization": "Bearer " + token} if token else {}
        c.request(method, path, body=json.dumps(body).encode() if body is not None else None, headers=h)
        r = c.getresponse()
        out = r.read()
        c.close()
        return r.status, (json.loads(out) if out else None)

    def test_the_phone_reports_and_the_mac_keeps_it(self):
        self.assertIn("diagnostics_v1", self.req("GET", "/m/capabilities", token=self.token)[1]["features"])
        self.assertEqual(401, self.req("POST", "/m/diagnostics/scroll", report())[0])
        self.assertEqual(400, self.req("POST", "/m/diagnostics/scroll", report(v=9), token=self.token)[0])
        self.assertEqual((200, {"ok": True}), self.req("POST", "/m/diagnostics/scroll", report(), token=self.token))
        stored = diag.read(self.state / "diagnostics" / "scroll.jsonl")
        self.assertEqual(1, len(stored))
        self.assertEqual((50, 8), (stored[0]["gestures"], len(stored[0]["device"])))


if __name__ == "__main__":
    unittest.main()
