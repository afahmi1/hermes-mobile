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
        self.sessions = voice.Sessions(self.clock)
        self.enterContext(patch.object(voice, "SESSIONS", self.sessions))
        self.tokens = {who: self.bridge.make_token(who) for who in ("phone", "other")}

        class Handler(self.bridge.H):
            def log_message(self, format, *args):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01})
        self.thread.start()
        self.addCleanup(self.stop_server)
        self.addCleanup(self.close_sessions)

    def close_sessions(self):
        for session in list(self.sessions.live.values()):
            self.sessions.close(session)
            session.idle_timer.join()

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

    def create(self, options=None):
        status, result = self.req("POST", voice.SESSIONS_PATH, options or {})
        self.assertEqual(status, 200, result)
        sid = result.pop("voice_session")
        self.assertRegex(sid, r"^vs_[0-9a-f]+$")
        self.assertEqual(result, {"rate": 24000, "format": "s16le", "channels": 1})
        return f"{voice.SESSIONS_PATH}/{sid}", self.sessions.live[sid]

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

    def test_device_auth_and_ownership_cover_every_session_action(self):
        self.assertEqual(self.req("POST", voice.SESSIONS_PATH, {}, who=None)[0], 401)
        path, session = self.create({"voice": "test-voice", "tone": "test-tone"})
        self.assertEqual(session.options, {"voice": "test-voice", "tone": "test-tone", "rate": 24000})
        for method, suffix in (("GET", "/audio"), ("POST", "/attach"), ("POST", "/barge"),
                               ("POST", "/say"), ("POST", "/feedback"), ("DELETE", "")):
            with self.subTest(suffix=suffix):
                self.assertEqual(self.req(method, path + suffix, who=None)[0], 401)
                self.assertEqual(self.req(method, path + suffix, who="other")[0], 404)
        self.assertEqual(self.req("DELETE", path), (200, {"ok": True}))
        self.assertEqual(self.req("DELETE", path)[0], 404)
        self.assertTrue(session.closed)

    def test_create_needs_fresh_health_and_unread_session_expires(self):
        self.assertTrue(self.has_voice())
        self.fake.down = True
        self.assertEqual(self.req("POST", voice.SESSIONS_PATH, {})[0], 503)
        self.fake.down = False
        path, session = self.create()
        self.clock.now += 119
        self.assertEqual(self.req("POST", path + "/feedback", {"signal": "thumbs_up"})[0], 200)
        self.clock.now += 1
        self.assertEqual(self.req("POST", path + "/feedback", {"signal": "thumbs_up"})[0], 404)
        self.assertTrue(session.closed)

    def test_feedback_validates_signal_and_say_queues_a_valid_line(self):
        path, _ = self.create()
        self.assertEqual(self.req("POST", path + "/feedback", {"signal": "bad"})[0], 400)
        self.assertEqual(self.req("POST", path + "/feedback", {"signal": []})[0], 400)
        for signal in ("interrupted", "repeat", "thumbs_up", "thumbs_down", "misheard"):
            fields = {"signal": signal, "utterance_id": "u-one", "note": "test"}
            self.assertEqual(self.req("POST", path + "/feedback", fields), (200, {"ok": True}))
            self.assertEqual(self.fake.feedback[-1], fields)
        self.assertEqual(self.req("POST", path + "/say", {"text": "Hey.", "kind": "reply"})[0], 400)
        self.assertEqual(self.req("POST", path + "/say", {"text": "Hey.", "kind": "notice"}), (200, {"ok": True}))
