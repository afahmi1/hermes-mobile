"""Live gateway/turn integration through the real mobile HTTP handler."""
import _isolation  # noqa: F401
import asyncio
import json
import time
from contextlib import asynccontextmanager
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch
from uuid import uuid4

from test_voice_fake_service import PCM
from test_voice_http import VoiceHTTPHarness, voice


def gateway_event(kind, seq=None, **payload):
    return {"type": kind, "seq": seq, "replay_epoch": "epoch", "admission_id": "a", "execution_generation": 7,
            "payload": {"admission_id": "a", **payload}}


def complete():
    return gateway_event("message.complete", status="complete", content="Terminal copy, not a delta.")


class Gateway:
    def __init__(self):
        self.calls = []
        self.events = [gateway_event("message.delta", text="Reply."), complete()]
        self.replay = []

    @asynccontextmanager
    async def connect(self, home):
        yield SimpleNamespace(events=asyncio.Queue())

    async def rpc(self, client, method, **params):
        self.calls.append((method, params))
        sid = params.get("session_id")
        if method == "session.resume":
            if self.replay:
                self.publish(client)
            return {"session_id": sid, "stored_session_id": sid, "revision": 1, "execution_generation": 7}
        if method == "prompt.submit":
            self.publish(client)
            return {"admission_id": "a", "status": "started", "execution_generation": 7}
        if method == "session.events.since":
            return {"events": self.replay}
        if method == "session.steer":
            return {"status": "queued"}
        return {}

    def publish(self, client):
        for item in self.events:
            client.events.put_nowait({"method": "event", "params": item})


class VoiceTurns(VoiceHTTPHarness):
    def setUp(self):
        super().setUp()
        self.enterContext(patch.object(voice, "KEEPALIVE_SECONDS", 0.05))
        self.turns = self.bridge.turns
        self.gateway = Gateway()
        for key, value in {"connect": self.gateway.connect, "_rpc": self.gateway.rpc, "TURNS": {},
                           "EVENT_HOOK": None, "ACTIVITY_HOOK": None, "_ledger_for": lambda *_: {},
                           "_cost_after": AsyncMock(return_value=None), "_recover_gap": AsyncMock(return_value=False)}.items():
            self.enterContext(patch.object(self.turns, key, value))
        self.enterContext(patch.object(self.bridge, "profile_ids", return_value=["default"]))
        self.enterContext(patch.object(self.bridge, "prepare_workspace_turn", return_value=None))
        self.enterContext(patch.object(self.bridge, "admissions_dir", return_value=self.bridge.STATE_DIR / "admissions"))

    def send_turn(self, data=None, *, sid="chat", who="phone", action="send-once"):
        body = {"text": "Keep café history.", **(data or {})}
        if action == "send-once":
            body.setdefault("submission_id", uuid4().hex)
        status, response = self.req("POST", f"/m/chat/default/{sid}/{action}", body, who)
        self.assertEqual(status, 202, response)
        return self.turns.get_turn(response["turn_id"])

    def bare_turn(self):
        turn = self.turns.Turn("default", self.bridge.HERMES, "chat", "", {})
        with self.turns.TURNS_LOCK:
            self.turns.TURNS[turn.id] = turn
        return turn

    def attach(self, path, turn):
        return self.req("POST", path + "/attach", {"turn_id": turn.id})

    def read_spoken(self, audio, turn, kind, text, *, index=0):
        frame_type, info = self.next_live(audio)
        self.assertEqual(frame_type, 1)
        self.assertEqual(info, {"type": "sentence_start", "index": index, "kind": kind, "turn_id": turn.id,
                                "spoken": text, "utterance_id": info["utterance_id"]})
        self.assertEqual(self.next_live(audio), (2, PCM))
        return info["utterance_id"]

    def events(self, turn):
        conn, response = self.exchange("GET", f"/m/turns/{turn.id}/events")
        try:
            self.assertEqual(response.status, 200)
            return [json.loads(line[6:]) for line in response.read().splitlines() if line.startswith(b"data: ")]
        finally:
            response.close()
            conn.close()

    def submits(self):
        return [params for method, params in self.gateway.calls if method == "prompt.submit"]

    def test_unmarked_send_has_exact_base_params_fingerprint_and_retry(self):
        submission = "b4fdbbcb1a2546ffaf9981695e972bb5"
        turn = self.send_turn({"submission_id": submission})
        self.wait_for(lambda: turn.done)
        self.assertEqual(self.submits(), [{"session_id": "chat", "submission_id": submission, "text": "Keep café history."}])
        # Captured from 8b7da15's bridge_receipts.fingerprint for this exact text-only send.
        self.assertEqual(turn.journal.get(turn.id)["fingerprint"],
                         "465ac661468f2bd1a292fa2a5a9be9a0b8d7d7bc5855887b559e5a06cd18965c")
        self.assertEqual(self.send_turn({"submission_id": submission}).id, turn.id)
        self.assertEqual(len(self.submits()), 1)
        self.assertEqual(self.fake.calls, [])

    def test_unknown_and_foreign_voice_sessions_are_text_only(self):
        path, session = self.create()
        for sid, voice_session, who in (("a", "vs_unknown", "phone"), ("b", session.id, "other")):
            turn = self.send_turn({"voice": {"session": voice_session}}, sid=sid, who=who)
            self.wait_for(lambda: turn.done)
        self.assertEqual(len(self.submits()), 2)
        self.assertTrue(all("voice_turn" not in params for params in self.submits()))
        self.assertFalse(self.fake.sessions)
        self.assertEqual(self.req("POST", path + "/attach", {"turn_id": "unknown"})[0], 404)

    def test_voice_send_taps_first_event_and_preserves_order_and_raw_classification(self):
        self.fake.transform = str.upper
        self.gateway.events = [gateway_event("tool.started", name="web_search"),
                               gateway_event("reasoning.delta", text="Hidden reasoning."),
                               gateway_event("message.delta", text="Checking that now. "),
                               gateway_event("message.delta", text="Found it"),
                               gateway_event("tool.started", name="read_file", preview="Hidden preview."),
                               gateway_event("approval.request", prompt_id="approve", description="read the next file"),
                               gateway_event("message.delta", text="Second."), complete()]
        path, session = self.create()
        audio = self.audio(path)
        body = {"voice": {"session": session.id}, "submission_id": uuid4().hex}
        turn = self.send_turn(body)
        for i, (kind, line) in enumerate((("ack", "CHECKING THAT NOW."), ("reply", "CHECKING THAT NOW."),
                                          ("reply", "FOUND IT"), ("prompt", "HERMES WANTS APPROVAL TO READ THE NEXT FILE; YOU CAN ANSWER ON SCREEN."),
                                          ("reply", "SECOND."))):
            self.read_spoken(audio, turn, kind, line, index=i)
        self.assertEqual(self.next_live(audio), (1, {"type": "turn_end", "turn_id": turn.id}))
        self.wait_for(lambda: turn.done)
        self.assertEqual(self.submits(), [{"session_id": "chat", "submission_id": body["submission_id"],
                                          "text": "Keep café history.", "voice_turn": True}])
        self.assertEqual(self.send_turn(body).id, turn.id)
        self.assertEqual(len(self.submits()), 1)
        self.assertEqual(len(self.fake.sessions), 1)

    def test_attach_only_speaks_new_events_neither_gateway_nor_phone_replay(self):
        self.gateway.replay = [gateway_event("message.delta", 2, text="Replay only. "),
                               gateway_event("clarify.request", 3, prompt_id="old", question="Old question?")]
        self.gateway.events = [gateway_event("message.delta", 4, text="Live answer. "), complete()]
        turn = self.bare_turn()
        turn.admission, turn.generation, turn.gateway_cursor = "a", 7, ("epoch", 1)
        turn.push("message.delta", delta="Before attach. ")
        path, _ = self.create()
        audio = self.audio(path)
        self.assertEqual(self.attach(path, turn), (200, {"ok": True}))
        self.assertEqual(self.attach(path, turn), (200, {"ok": True}))
        self.turns.run(self.turns._drive(turn), timeout=4)
        self.read_spoken(audio, turn, "reply", "Live answer.")
        self.assertEqual(self.next_live(audio), (1, {"type": "turn_end", "turn_id": turn.id}))
        expected = ["Before attach. ", "Replay only. ", "Live answer. "]
        for _ in range(2):
            self.assertEqual([e["delta"] for e in self.events(turn) if e["event"] == "message.delta"], expected)
        self.assertEqual(len(self.fake.sessions), 1)

    def test_restored_completed_receipt_cannot_attach_or_repeat_speech(self):
        turn = self.send_turn()
        self.wait_for(lambda: turn.done)
        path, session = self.create()
        with self.turns.TURNS_LOCK:
            del self.turns.TURNS[turn.id]
        old = self.send_turn({"submission_id": turn.submission, "voice": {"session": session.id}})
        self.assertTrue(old.restored and old.done)
        self.assertEqual(self.attach(path, old)[0], 404)
        self.assertIn("run.completed", [e["event"] for e in self.events(old)])
        self.assertEqual(len(self.submits()), 1)
        self.assertFalse(self.fake.sessions)

    def test_barge_flushes_inflight_pcm_and_only_next_voice_send_is_interrupted(self):
        entered, release = self.fake.stall("pcm")
        path, session = self.create()
        audio = self.audio(path)
        turn = self.bare_turn()
        self.assertEqual(self.attach(path, turn)[0], 200)
        turn.push("message.delta", delta="Cut this. ")
        _, start = self.next_live(audio)
        self.assertEqual(start["spoken"], "Cut this.")
        self.assertTrue(entered.wait(2))
        uid = start["utterance_id"]
        job = turn._voice_job
        try:
            self.assertEqual(self.req("POST", path + "/barge", {"utterance_id": uid, "heard_ms": 35}),
                             (200, {"ok": True}))
            self.assertEqual(self.next_live(audio), (1, {"type": "flushed"}))
            self.assertEqual(self.next_live(audio), (1, {"type": "turn_end", "turn_id": turn.id}))
            self.assertEqual(self.fake.feedback[-1], {"signal": "interrupted", "utterance_id": uid, "heard_ms": 35,
                                                      "session_id": job.upstream_id})
            self.assertFalse(turn.done)
            self.assertEqual(self.attach(path, turn)[0], 200)  # same attachment cannot unmute
            turn.push("message.delta", delta="Chat only after barge. ")
        finally:
            release.set()
        turn.push("run.completed")
        turn.finish()
        self.assertIn("Chat only after barge. ", [e.get("delta") for e in self.events(turn)])
        self.wait_for(lambda: job.upstream_id in self.fake.deleted)

        typed = self.send_turn(sid="typed")
        self.wait_for(lambda: typed.done)
        body = {"voice": {"session": session.id}}
        for i, action in enumerate(("send", "send-once")):
            spoken = self.send_turn(body, sid="voice" + str(i), action=action)
            self.read_spoken(audio, spoken, "reply", "Reply.")
            self.assertEqual(self.next_live(audio), (1, {"type": "turn_end", "turn_id": spoken.id}))
            self.wait_for(lambda: spoken.done)
        typed, next_voice, later = self.submits()
        self.assertNotIn("voice_turn", typed)
        self.assertEqual((next_voice["voice_turn"], next_voice["interrupted"], later["voice_turn"]), (True, True, True))
        self.assertNotIn("interrupted", later)

    def test_spoken_steer_uses_chained_aside_and_typed_steer_does_not(self):
        turn = self.bare_turn()
        turn.client, turn.generation = object(), 7
        path = f"/m/turns/{turn.id}/steer"
        for body in ({"text": "A spoken aside.", "spoken": True}, {"text": "A typed steer."}):
            status, response = self.req("POST", path, body)
            self.assertEqual((status, response.get("status")), (200, "steer_accepted"))
        calls = [params for method, params in self.gateway.calls if method == "session.steer"]
        self.assertEqual(calls, [{"session_id": "chat", "execution_generation": 7, "text": "A spoken aside.",
                                  "voice_aside": {"spoken": True, "mode": "chained"}},
                                 {"session_id": "chat", "execution_generation": 7, "text": "A typed steer."}])

    def test_slow_speech_times_out_without_delaying_push_or_sse(self):
        entered, release = self.fake.stall("text")
        path, _ = self.create()
        audio = self.audio(path)
        turn = self.bare_turn()
        self.assertEqual(self.attach(path, turn)[0], 200)
        job = turn._voice_job
        turn.push("message.delta", delta="First. ")
        self.assertTrue(entered.wait(2))
        try:
            before = time.monotonic()
            turn.push("message.delta", delta="Second. ")
            turn.push("run.completed")
            turn.finish()
            self.assertEqual([e.get("delta") for e in self.events(turn) if e["event"] == "message.delta"],
                             ["First. ", "Second. "])
            self.assertLess(time.monotonic() - before, 1.5)  # real upstream timeout is two seconds
            self.assertFalse(release.is_set())
            self.assertEqual(self.next_live(audio), (1, {"type": "turn_end", "turn_id": turn.id}))
            job.thread.join(3)
            self.assertFalse(job.thread.is_alive())
            self.assertIn(job.upstream_id, self.fake.deleted)
        finally:
            release.set()

    def test_raising_tap_and_upstream_error_leave_text_and_sse_intact(self):
        self.fake.fail_text = True
        path, _ = self.create()
        audio = self.audio(path)
        turn = self.bare_turn()
        self.assertEqual(self.attach(path, turn)[0], 200)
        with patch.object(self.turns, "VOICE_HOOK", side_effect=RuntimeError("Tap failure")):
            turn.push("message.delta", delta="Hook raised. ")
        turn.push("message.delta", delta="Upstream failed. ")
        turn.push("run.completed")
        turn.finish()
        self.assertEqual([e["delta"] for e in self.events(turn) if e["event"] == "message.delta"],
                         ["Hook raised. ", "Upstream failed. "])
        self.assertEqual(self.next_live(audio), (1, {"type": "turn_end", "turn_id": turn.id}))
        self.assertTrue(any(method == "POST" and path.endswith("/text") for method, path, _ in self.fake.calls))
