"""Voice routes on the real bridge handler, backed only by loopback fakes."""
import _isolation  # noqa: F401
import http.client
import importlib
import json
import os
import struct
import sys
import tempfile
import threading
import time
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

from test_voice_fake_service import FakeSpeech, PCM

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_voice as voice


class Clock:
    now = 100.0

    def __call__(self):
        return self.now


class VoiceHTTPHarness(unittest.TestCase):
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
        with self.sessions.lock:
            sessions = list(self.sessions.live.values())
        for session in sessions:
            with session.cond:
                jobs = list(session.jobs)
            self.sessions.close(session)
            session.idle_timer.join()
            for job in jobs:
                job.thread.join(3)
                self.assertFalse(job.thread.is_alive())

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

    def audio(self, path):
        conn, response = self.exchange("GET", path + "/audio")
        self.addCleanup(conn.close)
        self.addCleanup(response.close)
        self.assertEqual(response.status, 200)
        for key, value in {"Content-Type": "application/x-prometheus-voice", "Cache-Control": "no-store",
                           "X-Accel-Buffering": "no", "Connection": "close", "Content-Length": None}.items():
            self.assertEqual(response.getheader(key), value)
        return response

    @staticmethod
    def next_frame(response):
        head = response.read(5)
        if not head:
            return None
        kind, length = struct.unpack(">BI", head)
        payload = response.read(length)
        return kind, json.loads(payload) if kind == 1 else payload

    def next_live(self, response):
        for _ in range(80):
            result = self.next_frame(response)
            if result != (1, {"type": "keepalive"}):
                return result
        self.fail("No live frame after 80 keepalives")

    def wait_for(self, predicate):
        deadline = time.monotonic() + 3
        while not predicate() and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertTrue(predicate())


class VoiceHTTP(VoiceHTTPHarness):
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

    def test_feedback_validates_signal_and_say_accepts_a_valid_line(self):
        path, _ = self.create()
        self.assertEqual(self.req("POST", path + "/feedback", {"signal": "bad"})[0], 400)
        self.assertEqual(self.req("POST", path + "/feedback", {"signal": []})[0], 400)
        for signal in ("interrupted", "repeat", "thumbs_up", "thumbs_down", "misheard"):
            fields = {"signal": signal, "utterance_id": "u-one", "note": "test"}
            self.assertEqual(self.req("POST", path + "/feedback", fields), (200, {"ok": True}))
            self.assertEqual(self.fake.feedback[-1], fields)
        self.assertEqual(self.req("POST", path + "/say", {"text": "Hey.", "kind": "reply"})[0], 400)
        self.assertEqual(self.req("POST", path + "/say", {"text": "Hey.", "kind": "notice"}), (200, {"ok": True}))

    def assert_line(self, audio, kind, text):
        frame_type, info = self.next_live(audio)
        self.assertEqual(frame_type, 1)
        self.assertEqual(info, {"type": "sentence_start", "index": 0, "utterance_id": info["utterance_id"],
                                "kind": kind, "spoken": text})
        self.assertEqual(self.next_live(audio), (2, PCM))
        return info["utterance_id"]

    def test_audio_delivers_heartbeats_say_pcm_feedback_and_end(self):
        self.enterContext(patch.object(voice, "KEEPALIVE_SECONDS", 0.05))
        self.fake.transform = str.upper
        path, _ = self.create({"voice": "test-voice", "tone": "test-tone"})
        audio = self.audio(path)
        self.assertEqual(self.next_frame(audio), (1, {"type": "keepalive"}))
        self.assertEqual(self.req("POST", path + "/say", {"text": "Ready.", "kind": "status"})[0], 200)
        uid = self.assert_line(audio, "status", "READY.")
        upstream = uid.split(":")[0]
        self.assertIn(("POST", "/v1/sessions", {"voice": "test-voice", "tone": "test-tone", "rate": 24000}),
                      self.fake.calls)
        self.assertEqual(self.req("POST", path + "/feedback", {"signal": "misheard", "utterance_id": uid})[0], 200)
        self.assertEqual(self.fake.feedback[-1], {"signal": "misheard", "utterance_id": uid, "session_id": upstream})
        self.assertEqual(self.req("DELETE", path)[0], 200)
        self.assertEqual(self.next_live(audio), (1, {"type": "end"}))
        self.assertIsNone(self.next_frame(audio))
        self.wait_for(lambda: upstream in self.fake.deleted)

    def test_second_reader_replaces_first_and_does_not_replay_audio(self):
        self.enterContext(patch.object(voice, "KEEPALIVE_SECONDS", 0.05))
        path, session = self.create()
        first = self.audio(path)
        self.req("POST", path + "/say", {"text": "First.", "kind": "status"})
        self.assert_line(first, "status", "First.")
        second = self.audio(path)
        self.assertIsNone(self.next_live(first))
        self.assertEqual(self.next_frame(second), (1, {"type": "keepalive"}))
        self.assertFalse(session.closed)
        self.req("POST", path + "/say", {"text": "Second.", "kind": "notice"})
        self.assert_line(second, "notice", "Second.")

    def test_disconnect_cancels_active_upstream_and_can_reconnect_without_replay(self):
        self.enterContext(patch.object(voice, "KEEPALIVE_SECONDS", 0.05))
        entered, release = self.fake.stall("text")
        path, session = self.create()
        audio = self.audio(path)
        self.assertEqual(self.req("POST", path + "/say", {"text": "Will be cut.", "kind": "notice"})[0], 200)
        self.assertTrue(entered.wait(2))
        with session.cond:
            job = session.jobs[0]
        try:
            audio.close()
            self.wait_for(lambda: session.reader is None)
        finally:
            release.set()
        job.thread.join(3)
        self.assertFalse(job.thread.is_alive())
        self.assertTrue(job.audio_done.is_set())
        self.assertIn(job.upstream_id, self.fake.deleted)
        self.assertFalse(session.closed)
        reconnected = self.audio(path)
        self.assertEqual(self.next_frame(reconnected), (1, {"type": "keepalive"}))
        self.req("POST", path + "/say", {"text": "New line.", "kind": "notice"})
        self.assert_line(reconnected, "notice", "New line.")

    def test_truncated_upstream_frame_is_dropped_and_next_line_recovers(self):
        self.enterContext(patch.object(voice, "KEEPALIVE_SECONDS", 0.05))
        self.fake.truncate_audio = True
        path, _ = self.create()
        audio = self.audio(path)
        self.req("POST", path + "/say", {"text": "First.", "kind": "status"})
        _, info = self.next_live(audio)
        self.assertEqual(info["type"], "sentence_start")
        self.assertEqual(self.next_frame(audio), (1, {"type": "keepalive"}))
        self.fake.truncate_audio = False
        self.req("POST", path + "/say", {"text": "Recovered.", "kind": "notice"})
        self.assert_line(audio, "notice", "Recovered.")

    def test_device_revocation_closes_idle_audio(self):
        path, session = self.create()
        audio = self.audio(path)
        self.assertTrue(self.bridge.devices().revoke(session.owner))
        self.assertIsNone(self.next_frame(audio))
        self.wait_for(lambda: session.reader is None)
        self.assertEqual(self.req("GET", path + "/audio")[0], 401)
