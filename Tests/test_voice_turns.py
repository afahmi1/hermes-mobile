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


class VoiceTurnHarness(VoiceHTTPHarness):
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

    def latency_rows(self):
        path = self.bridge.STATE_DIR / "diagnostics" / "voice-latency.jsonl"
        try:
            return [json.loads(line) for line in path.read_text().splitlines()]
        except OSError:
            return []

    def one_row(self):
        self.wait_for(lambda: len(self.latency_rows()) >= 1)
        rows = self.latency_rows()
        self.assertEqual(len(rows), 1)
        return rows[0]


class VoiceTurns(VoiceTurnHarness):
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
        for i, (kind, line) in enumerate((("reply", "CHECKING THAT NOW."),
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
        self.enterContext(patch.object(voice, "SPEECH_WAIT", 2.0))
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
            self.assertLess(time.monotonic() - before, 1.5)  # the speech job waits two seconds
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

    ORDER = ("request_received", "gateway_connected", "prompt_submitted", "first_event", "first_text_delta",
             "first_sentence_ready", "speech_request_sent", "speech_first_pcm", "phone_first_pcm_queued",
             "phone_first_pcm_written")

    def test_voice_turn_writes_one_ordered_content_free_row(self):
        path, session = self.create()
        audio = self.audio(path)
        turn = self.send_turn({"voice": {"session": session.id, "speech_end_to_send_ms": 840, "hold_ms": 700}})
        self.read_spoken(audio, turn, "reply", "Reply.")
        self.assertEqual(self.next_live(audio), (1, {"type": "turn_end", "turn_id": turn.id}))
        row = self.one_row()
        print("sample latency row:", json.dumps(row, separators=(",", ":")))
        ms = row["ms"]
        self.assertEqual(ms["request_received"], 0)
        self.assertTrue(set(self.ORDER) <= set(ms), ms)
        seen = [ms[k] for k in self.ORDER]
        self.assertEqual(seen, sorted(seen))
        self.assertGreaterEqual(ms["turn_finished"], ms["first_text_delta"])
        self.assertEqual((row["sentences"], row["tools"], row["end"], row["phone_pcm"]), (1, 0, "finished", "written"))
        self.assertGreater(row["reply_chars"], 0)
        self.assertEqual((row["speech_end_to_send_ms"], row["hold_ms"], row["phone_timing"]), (840, 700, True))
        self.assertRegex(row["started_at"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$")
        raw = (self.bridge.STATE_DIR / "diagnostics" / "voice-latency.jsonl").read_text()
        for private in ("Reply", "café", "chat", turn.id, session.id):
            self.assertNotIn(private, raw)
        import stat
        self.assertEqual(stat.S_IMODE((self.bridge.STATE_DIR / "diagnostics" / "voice-latency.jsonl").stat().st_mode), 0o600)

    def test_a_tool_turn_records_the_first_tool_and_the_model(self):
        self.gateway.events = [gateway_event("tool.started", name="web_search"),
                               gateway_event("tool.started", name="read_file"),
                               gateway_event("session.usage", usage={"model": "test-model", "provider": "test-provider"}),
                               gateway_event("message.delta", text="Done."), complete()]
        path, session = self.create()
        audio = self.audio(path)
        turn = self.send_turn({"voice": {"session": session.id}})
        self.read_spoken(audio, turn, "reply", "Done.")
        self.assertEqual(self.next_live(audio), (1, {"type": "turn_end", "turn_id": turn.id}))
        row = self.one_row()
        self.assertEqual(row["tools"], 2)
        self.assertLessEqual(row["ms"]["first_tool_started"], row["ms"]["first_text_delta"])
        self.assertEqual((row["model"], row["provider"]), ("test-model", "test-provider"))
        self.assertFalse(row["phone_timing"])
        self.assertNotIn("hold_ms", row)

    def test_a_barged_turn_still_writes_the_stages_it_reached(self):
        self.gateway.events = [gateway_event("message.delta", text="Cut this one. ")]  # never completes
        path, session = self.create()
        audio = self.audio(path)
        turn = self.send_turn({"voice": {"session": session.id}})
        self.read_spoken(audio, turn, "reply", "Cut this one.")
        self.assertEqual(self.req("POST", path + "/barge", {})[0], 200)
        row = self.one_row()
        self.assertEqual(row["end"], "cut")
        self.assertNotIn("turn_finished", row["ms"])
        self.assertIn("speech_first_pcm", row["ms"])
        self.assertIn("first_sentence_ready", row["ms"])

    def test_a_session_closed_before_audio_still_writes_a_row(self):
        self.gateway.events = []
        path, session = self.create()
        turn = self.send_turn({"voice": {"session": session.id}})
        self.wait_for(lambda: getattr(turn.latency, "marks", {}).get("prompt_submitted"))
        self.assertEqual(self.req("DELETE", path)[0], 200)
        row = self.one_row()
        self.assertEqual((row["end"], row["phone_pcm"], row["sentences"]), ("cut", "none", 0))
        self.assertEqual(row["ms"]["request_received"], 0)
        self.assertIn("gateway_connected", row["ms"])
        self.assertNotIn("first_text_delta", row["ms"])

    def test_phone_fields_are_ignored_unless_small_non_negative_integers(self):
        path, session = self.create()
        audio = self.audio(path)
        for i, bad in enumerate(({"speech_end_to_send_ms": -1, "hold_ms": 60000}, {"speech_end_to_send_ms": True, "hold_ms": "7"},
                                 {"speech_end_to_send_ms": 1.5, "hold_ms": None}, {"speech_end_to_send_ms": [3], "hold_ms": {}})):
            turn = self.send_turn({"voice": {"session": session.id, **bad}}, sid="bad%d" % i)
            self.read_spoken(audio, turn, "reply", "Reply.")
            self.assertEqual(self.next_live(audio), (1, {"type": "turn_end", "turn_id": turn.id}))
            self.wait_for(lambda: len(self.latency_rows()) == i + 1)
        for row in self.latency_rows():
            self.assertFalse(row["phone_timing"])
            self.assertNotIn("hold_ms", row)
            self.assertNotIn("speech_end_to_send_ms", row)
        turn = self.send_turn({"voice": {"session": session.id, "speech_end_to_send_ms": 0, "hold_ms": 59999}}, sid="edge")
        self.read_spoken(audio, turn, "reply", "Reply.")
        self.wait_for(lambda: len(self.latency_rows()) == 5)
        last = self.latency_rows()[-1]
        self.assertEqual((last["speech_end_to_send_ms"], last["hold_ms"]), (0, 59999))

    def test_typed_and_unknown_session_sends_leave_no_row_and_no_recorder(self):
        typed = self.send_turn()
        self.wait_for(lambda: typed.done)
        other = self.send_turn({"voice": {"session": "vs_unknown", "hold_ms": 5}}, sid="x")
        self.wait_for(lambda: other.done)
        self.assertIsNone(getattr(typed, "latency", None))
        self.assertIsNone(getattr(other, "latency", None))
        self.assertEqual(self.latency_rows(), [])
        self.assertEqual(self.submits()[0], {"session_id": "chat", "submission_id": typed.submission, "text": "Keep café history."})

    def warm_wait(self, count):
        self.wait_for(lambda: self.fake.warm_count() >= count)

    def test_create_warms_once_and_a_send_warms_again(self):
        path, session = self.create()
        self.warm_wait(1)
        self.assertEqual(self.fake.warm_count(), 1)
        self.wait_for(lambda: self.sessions.warm.current is None)
        audio = self.audio(path)
        turn = self.send_turn({"voice": {"session": session.id}})
        self.read_spoken(audio, turn, "reply", "Reply.")
        self.warm_wait(2)
        self.assertEqual(self.fake.warm_count(), 2)
        self.assertEqual(self.fake.calls[-1][2] if self.fake.calls[-1][1] == "/v1/warm" else {}, {})

    def test_the_row_records_the_warm_result(self):
        path, session = self.create()
        self.wait_for(lambda: self.sessions.warm.current is None)
        audio = self.audio(path)
        turn = self.send_turn({"voice": {"session": session.id}})
        self.read_spoken(audio, turn, "reply", "Reply.")
        self.assertEqual(self.next_live(audio), (1, {"type": "turn_end", "turn_id": turn.id}))
        row = self.one_row()
        self.assertEqual((row["speech_warm"], row["speech_warm_ms"]), ("warmed", 42))

    def test_a_skipped_warm_is_labelled_skipped(self):
        self.fake.warm_body = {"ok": True, "skipped": True, "ms": 0.0}
        path, session = self.create()
        self.wait_for(lambda: self.sessions.warm.current is None)
        audio = self.audio(path)
        turn = self.send_turn({"voice": {"session": session.id}})
        self.read_spoken(audio, turn, "reply", "Reply.")
        self.assertEqual(self.one_row()["speech_warm"], "skipped")

    def test_a_hanging_warm_never_delays_create_or_send_and_reads_pending(self):
        self.fake.warm_delay = 5
        start = time.monotonic()
        path, session = self.create()
        self.assertLess(time.monotonic() - start, 0.5)
        audio = self.audio(path)
        start = time.monotonic()
        turn = self.send_turn({"voice": {"session": session.id}})
        self.assertLess(time.monotonic() - start, 0.5)
        self.read_spoken(audio, turn, "reply", "Reply.")
        self.assertEqual(self.next_live(audio), (1, {"type": "turn_end", "turn_id": turn.id}))
        row = self.one_row()
        self.assertEqual(row["speech_warm"], "pending")
        self.assertNotIn("speech_warm_ms", row)
        self.assertEqual(self.fake.warm_count(), 1)  # one call in flight, not one per turn

    def test_a_404_stops_warm_calls_until_the_backoff_passes(self):
        self.fake.warm_status = 404
        path, session = self.create()
        self.warm_wait(1)
        self.wait_for(lambda: self.sessions.warm.current is None)
        audio = self.audio(path)
        turn = self.send_turn({"voice": {"session": session.id}})
        self.read_spoken(audio, turn, "reply", "Reply.")
        self.assertEqual(self.fake.warm_count(), 1)
        row = self.one_row()
        self.assertEqual(row["speech_warm"], "unavailable")
        self.assertNotIn("speech_warm_ms", row)
        self.clock.now += voice.WARM_BACKOFF + 1
        self.fake.warm_status = 200
        self.send_turn({"voice": {"session": session.id}}, sid="again")
        self.warm_wait(2)
        self.assertEqual(self.fake.warm_count(), 2)

    def test_the_latency_model_is_the_live_usage_and_the_chat_model_is_labelled_session(self):
        self.gateway.events = [gateway_event("session.usage", usage={"model": "voice-model"}),
                               gateway_event("message.delta", text="Done."),
                               gateway_event("message.complete", status="complete", content="Done.",
                                             usage={"model": "chat-model"})]
        path, session = self.create()
        audio = self.audio(path)
        turn = self.send_turn({"voice": {"session": session.id}})
        self.read_spoken(audio, turn, "reply", "Done.")
        row = self.one_row()
        self.assertEqual((row["model"], row["session_model"]), ("voice-model", "chat-model"))

    def test_without_a_live_usage_event_no_model_is_claimed(self):
        self.gateway.events = [gateway_event("message.delta", text="Done."),
                               gateway_event("message.complete", status="complete", content="Done.",
                                             usage={"model": "chat-model"})]
        path, session = self.create()
        audio = self.audio(path)
        turn = self.send_turn({"voice": {"session": session.id}})
        self.read_spoken(audio, turn, "reply", "Done.")
        row = self.one_row()
        self.assertNotIn("model", row)
        self.assertEqual(row["session_model"], "chat-model")
