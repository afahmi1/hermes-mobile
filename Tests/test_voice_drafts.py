"""Voice drafts (contract v1.4, "Drafts") on the real bridge handler: fake gateway, fake speech, fake lean models."""
import _isolation  # noqa: F401
import os
import queue
import threading
import time
import unittest
from types import SimpleNamespace
from unittest.mock import patch
from uuid import uuid4

from test_voice_lane import LaneHarness

import bridge_lane as lane
import bridge_lane_drafts as drafts
import voice_lane_fixtures as fx


class StepModel(lane.LaneModel):
    """A lean model the test drives. `reply(words)` gives a call's deltas at once; without it each call waits on its
    own feed: put text, or None to end the reply. Every call is kept with its words and its cancel event."""

    provider, model = "fake", "fake-lane"

    def __init__(self, reply=None):
        self.reply = reply
        self.calls = []
        self.lock = threading.Lock()

    def stream(self, system, messages, cancel):
        call = SimpleNamespace(words=messages[-1]["content"], messages=messages, feed=queue.Queue(), cancel=cancel)
        with self.lock:
            self.calls.append(call)
        if self.reply is not None:
            yield from self.reply(call.words)
            return
        while not cancel.is_set():
            try:
                item = call.feed.get(timeout=0.01)
            except queue.Empty:
                continue
            if item is None:
                return
            yield item

    def call(self, n=0):
        with self.lock:
            return self.calls[n]


def draft_id():
    return "vd_" + uuid4().hex[:16]


class DraftHarness(LaneHarness):
    """Mode `on` with a sink that records, a fresh draft store and one voice session with its phone reader open."""

    mode = "on"

    def setUp(self):
        super().setUp()
        self.sink = fx.RecordingSink()
        self.enterContext(patch.object(lane, "SINK", self.sink))
        self.store = drafts.Store()
        self.enterContext(patch.object(drafts, "STORE", self.store))
        self.addCleanup(self.store.clear)
        self.path, self.session = self.create()
        self.audio_stream = self.audio(self.path)
        self.wait_for(lambda: self.fake.warm_count() >= 1)  # creating the voice session warms speech; drafts never do
        self.speech_before = len(self.fake.calls)

    def post_draft(self, text="What should I have for dinner?", *, did=None, sid="chat", profile="default",
                   path=None, who="phone", **extra):
        body = {"draft_id": did or draft_id(), "profile": profile, "session": sid, "text": text, **extra}
        return self.req("POST", (path or self.path) + "/draft", body, who)

    def open_draft(self, text="What should I have for dinner?", **kwargs):
        status, body = self.post_draft(text, **kwargs)
        self.assertEqual(status, 202, body)
        return body["draft_id"], self.store.drafts[self.session.id]

    def delete_draft(self, did, *, path=None, who="phone"):
        return self.req("DELETE", (path or self.path) + "/draft/" + did, None, who)

    def has_drafts(self):
        status, data = self.req("GET", "/m/capabilities")
        self.assertEqual(status, 200)
        return drafts.FEATURE in data["features"]

    def assert_quiet(self, audio=None, frames=4):
        """Only keepalives on the phone's audio stream."""
        for _ in range(frames):
            self.assertEqual(self.next_frame(audio or self.audio_stream), (1, {"type": "keepalive"}))

    def assert_nothing_left_memory(self):
        """The contract's must-never list for drafts that no send used."""
        self.assertEqual(self.gateway.calls, [])
        self.assertEqual((self.sink.calls, self.sink.asked), ([], []))
        self.assertEqual(self.turns.TURNS, {})
        self.assertEqual(self.fake.calls[self.speech_before:], [])
        journal = self.bridge.STATE_DIR / "admissions"
        self.assertTrue(not journal.exists() or self.turns.primary_journal(journal).pending() == [])
        self.assertEqual(self.latency_rows(), [])
        self.assertFalse((self.bridge.STATE_DIR / lane.SHADOW_NAME).exists())


class DraftRoutes(DraftHarness):
    def test_the_capability_and_both_routes_exist_only_while_the_lane_is_effectively_on(self):
        self.assertTrue(self.has_drafts())
        did, _ = self.open_draft()
        self.assertEqual(self.delete_draft(did), (200, {"ok": True}))
        calls = len(self.model.calls)  # at most the one draft above
        off = {"off": {lane.MODE_ENV: "off"}, "shadow": {lane.MODE_ENV: "shadow"},
               "no route": {lane.PROVIDER_ENV: "", lane.MODEL_ENV: ""}}
        for name, env in off.items():
            with self.subTest(name), patch.dict(os.environ, env):
                self.assertFalse(self.has_drafts())
                self.assertEqual(self.post_draft()[0], 404)
                self.assertEqual(self.delete_draft(draft_id())[0], 404)
        with patch.object(lane, "SINK", lane.ExchangeSink()):  # `on` without a sink that records acts as shadow
            self.assertFalse(self.has_drafts())
            self.assertEqual(self.post_draft(), (404, {"error": "Voice drafts are off."}))
        self.assertEqual(len(self.model.calls), calls)  # no draft made a lean call while drafts were off
        self.assertEqual(self.store.drafts, {})
        self.assertTrue(self.has_drafts())

    def test_a_draft_runs_the_lean_call_in_memory_and_answers_202_at_once(self):
        did, run = self.open_draft()
        self.assertRegex(did, r"^vd_[0-9a-f]{16}$")
        self.wait_for(lambda: run.decision() == "fast")
        self.assertEqual(run.held, [("start", None), ("text", fx.FAST_TEXT)])
        self.assertEqual(self.model.calls[0][1][-1], {"role": "user", "content": "What should I have for dinner?"})
        self.wait_for(lambda: self.store.snapshot()[1] == 0)  # its lean call is over; the draft stays open
        self.assertIs(self.store.drafts[self.session.id], run)
        self.assert_quiet()
        self.assert_nothing_left_memory()

    def test_a_retried_post_keeps_the_running_draft(self):
        self.model = StepModel()
        did, run = self.open_draft()
        self.assertEqual(self.post_draft(did=did), (202, {"draft_id": did}))
        self.assertIs(self.store.drafts[self.session.id], run)
        self.wait_for(lambda: len(self.model.calls) == 1)
        time.sleep(0.05)
        self.assertEqual(len(self.model.calls), 1)

    def test_a_new_draft_replaces_and_cancels_the_old_one(self):
        self.model = StepModel()
        first, old = self.open_draft("What should I have")
        self.wait_for(lambda: len(self.model.calls) == 1)
        second, new = self.open_draft("What should I have for dinner?")
        self.assertNotEqual(first, second)
        self.assertTrue(self.model.call(0).cancel.is_set())
        self.assertEqual((old.decision(), new.decision()), ("gone", "pending"))
        self.assertEqual(self.store.drafts, {self.session.id: new})
        self.wait_for(lambda: len(self.model.calls) == 2)
        self.assertEqual(self.store.snapshot()[1], 1)  # the old call no longer counts
        self.assertEqual(self.delete_draft(first), (200, {"ok": True}))  # an old id drops nothing
        self.assertIs(self.store.drafts[self.session.id], new)
        self.assert_nothing_left_memory()

    def test_delete_cancels_the_lean_call_and_always_answers_ok(self):
        self.model = StepModel()
        did, run = self.open_draft()
        self.wait_for(lambda: len(self.model.calls) == 1)
        self.model.call().feed.put("Sure, sounds good. ")
        self.wait_for(lambda: run.held)
        self.assertEqual(self.delete_draft(did, who="other"), (200, {"ok": True}))  # another phone cannot drop it
        self.assertIs(self.store.drafts[self.session.id], run)
        self.assertEqual(self.delete_draft(did), (200, {"ok": True}))
        self.assertTrue(self.model.call().cancel.is_set())
        self.assertEqual((run.decision(), run.held, self.store.drafts), ("gone", [], {}))
        self.wait_for(lambda: self.store.snapshot()[1] == 0)
        for gone in (did, draft_id(), "not-a-draft-id"):
            self.assertEqual(self.delete_draft(gone), (200, {"ok": True}))
        self.assertEqual(self.delete_draft(did, path="/m/voice/sessions/vs_0123"), (200, {"ok": True}))
        self.assert_quiet()
        self.assert_nothing_left_memory()

    def test_a_draft_dies_after_ttl_without_pausing_the_lane(self):
        self.enterContext(patch.object(drafts, "TTL", 0.3))
        self.model = StepModel()
        _, hung = self.open_draft()
        self.wait_for(lambda: hung.decision() == "gone")  # its own deadline: no send needed
        self.assertTrue(self.model.call(0).cancel.is_set())
        self.assertTrue(lane.BACKOFF.open())
        self.model.reply = lambda words: ["Yes, ", "it is."]
        _, done = self.open_draft("Is it ready?")
        self.wait_for(lambda: done.decision() == "fast")
        time.sleep(0.35)
        self.assertEqual(self.store.take(("default", "elsewhere"), None, None, None), None)  # any visit sweeps it
        self.assertEqual((done.decision(), self.store.drafts), ("gone", {}))
        self.assert_nothing_left_memory()

    def test_ending_the_voice_session_ends_its_draft(self):
        self.model = StepModel()
        _, run = self.open_draft()
        self.wait_for(lambda: len(self.model.calls) == 1)
        self.assertEqual(self.req("DELETE", self.path), (200, {"ok": True}))
        self.assertTrue(self.model.call().cancel.is_set())
        self.assertEqual((run.decision(), self.store.drafts), ("gone", {}))
        self.assertEqual(self.post_draft()[0], 404)

    def test_unknown_or_foreign_voice_sessions_404_and_bodies_are_checked(self):
        self.assertEqual(self.post_draft(path="/m/voice/sessions/vs_0123")[0], 404)
        self.assertEqual(self.post_draft(who="other"), (404, {"error": "Unknown voice session."}))
        self.assertEqual(self.post_draft(who=None)[0], 401)
        bad = {"draft_id": ("vd_123", "vd_" + "A" * 16, "x" * 19, 7), "profile": ("", "Default", None, "nobot"),
               "session": ("", "../chat", "a b", 3), "text": ("", "  ", "?!", "x" * (drafts.MAX_WORDS + 1), None)}
        for field, values in bad.items():
            for value in values:
                with self.subTest(field=field, value=value):
                    body = {"draft_id": draft_id(), "profile": "default", "session": "chat", "text": "Hi there",
                            field: value}
                    status, _ = self.req("POST", self.path + "/draft", body)
                    self.assertEqual(status, 400)
        self.assertEqual(self.req("GET", self.path + "/draft")[0], 405)
        self.assertEqual(self.req("POST", self.path + "/draft/" + draft_id(), {})[0], 405)
        self.assertEqual(self.model.calls, [])
        self.assertEqual(self.store.drafts, {})

    def test_409_when_the_chat_has_a_turn_running_or_answers_as_an_agent_turn(self):
        turn = self.turns.Turn("default", self.bridge.HERMES, "chat", "", {})
        with self.turns.TURNS_LOCK:
            self.turns.TURNS[turn.id] = turn
        self.assertEqual(self.post_draft()[0], 409)
        self.assertEqual(self.post_draft(sid="other")[0], 202)
        turn.finish()
        self.assertEqual(self.post_draft()[0], 202)
        with patch.object(self.bridge, "draft_scoped", return_value=True):  # a project or persona chat
            self.assertEqual(self.post_draft(sid="project"), (409, {"error": "Project and persona chats answer as "
                                                                             "agent turns."}))
        self.assertEqual(self.bridge.draft_scoped("default", "chat"), False)

    def test_409_while_the_lane_is_paused_or_cold(self):
        lane.BACKOFF.fail()
        self.assertEqual(self.post_draft(), (409, {"error": "The voice lane is paused."}))
        self.clock.now += lane.FAIL_BACKOFF + 1
        self.model.cold = True
        self.assertEqual(self.post_draft(), (409, {"error": "The voice lane is warming up."}))
        self.wait_for(lambda: self.model.ready())  # the refused draft warmed the client for the next one
        self.assertEqual(self.post_draft()[0], 202)
        self.assertEqual(self.model.warms, 1)


if __name__ == "__main__":
    unittest.main()
