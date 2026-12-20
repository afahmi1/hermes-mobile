"""Voice routes on the real bridge handler, backed only by loopback fakes."""
import _isolation  # noqa: F401
import http.client
import importlib
import json
import os
import sys
import tempfile
import threading
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

from test_voice_fake_service import FakeSpeech

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_voice as voice


class Clock:
    now = 100.0

    def __call__(self):
        return self.now


class VoiceHTTP(unittest.TestCase):
    def setUp(self):
        home = self.enterContext(tempfile.TemporaryDirectory())
        with patch.dict(os.environ, HERMES_HOME=home):
            self.bridge = importlib.import_module("hermes_mobile_bridge")
        self.enterContext(patch.object(self.bridge, "HERMES", Path(home)))
        state = Path(home) / "mobile"
        state.mkdir()
        self.enterContext(patch.object(self.bridge, "STATE_DIR", state))
        self.fake = self.enterContext(FakeSpeech())
        self.enterContext(patch.dict(os.environ, PVOICE_URL=self.fake.url))
        self.clock = Clock()
        self.enterContext(patch.object(voice, "HEALTH", voice.Health(self.clock)))
        self.tokens = {who: self.bridge.make_token(who) for who in ("phone", "other")}

        class Handler(self.bridge.H):
            def log_message(self, format, *args):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01})
        self.thread.start()
        self.addCleanup(self.stop_server)

    def stop_server(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def exchange(self, method, path, body=None, who="phone"):
        conn = http.client.HTTPConnection(*self.server.server_address, timeout=4)
        headers = {"Authorization": "Bearer " + self.tokens[who]} if who else {}
        if body is not None:
            headers["Content-Type"] = "application/json"
        conn.request(method, path, None if body is None else json.dumps(body), headers=headers)
        return conn, conn.getresponse()

    def req(self, method, path, body=None, who="phone"):
        conn, response = self.exchange(method, path, body, who)
        try:
            return response.status, json.load(response)
        finally:
            response.close()
            conn.close()

    def has_voice(self):
        status, data = self.req("GET", "/m/capabilities")
        self.assertEqual(status, 200)
        return "voice_v1" in data["features"]

    def test_capability_requires_loaded_health_and_caches_both_results(self):
        self.fake.loaded = False
        self.assertFalse(self.has_voice())
        self.fake.loaded = True
        self.assertFalse(self.has_voice())
        self.clock.now += 5
        self.assertTrue(self.has_voice())
        self.fake.down = True
        self.assertTrue(self.has_voice())
        self.clock.now += 5
        self.assertFalse(self.has_voice())
        self.assertEqual(len([call for call in self.fake.calls if call[1] == "/health"]), 3)

    def test_capabilities_still_succeeds_when_health_stalls_or_url_is_bad(self):
        entered, release = self.fake.stall("health")
        try:
            self.assertFalse(self.has_voice())
            self.assertTrue(entered.is_set())
        finally:
            release.set()
        with patch.dict(os.environ, PVOICE_URL="not-an-http-url"):
            self.assertFalse(self.has_voice())
