"""Voice drafts (contract v1.4, "Drafts") on the real bridge handler: fake gateway, fake speech, fake lean models."""
import _isolation  # noqa: F401
import json
import os
import queue
import re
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

    def call_for(self, words):
        """The call made for `words` (None until it starts)."""
        with self.lock:
            return next((call for call in self.calls if call.words == words), None)


def draft_id():
    return "vd_" + uuid4().hex[:16]


class DraftHarness(LaneHarness):
    """Mode `on` with a sink that records, a fresh draft store and one voice session with its phone reader open."""

    mode = "on"
    WORDS = "What should I have for dinner?"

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
        return body["draft_id"], self.store.drafts[(kwargs.get("path") or self.path).rsplit("/", 1)[1]]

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

    def confirm(self, did=None, text=None, *, sid="chat", **extra):
        text = self.WORDS if text is None else text
        voice = {"session": self.session.id, **({"draft": did} if did else {})}
        return self.send_turn({"text": text, "voice": voice, **extra}, sid=sid)

    def spoken_until_end(self, turn):
        """Every sentence spoken for `turn` on the phone's audio stream, until its turn_end."""
        spoken = []
        while True:
            kind, info = self.next_live(self.audio_stream)
            if kind == 1 and info["type"] == "turn_end":
                self.assertEqual(info["turn_id"], turn.id)
                break
            if kind == 1 and info["type"] == "sentence_start":
                self.assertEqual(info["turn_id"], turn.id)
                spoken.append(info["spoken"])
        self.wait_for(lambda: turn.done)
        return spoken

    def answered_once(self, turn, text):
        """One run.started (fast), the reply's deltas with no gap and no repeat, one run.completed, recorded once."""
        events = self.events(turn)
        self.assertEqual([e["event"] for e in events if e["event"] != "message.delta"],
                         ["run.started", "run.completed"])
        self.assertEqual(events[0]["lane"], "fast")
        self.assertEqual("".join(e["delta"] for e in events if e["event"] == "message.delta"), text)
        self.assertEqual(events[-1]["output"], text)
        self.assertEqual(self.sink.calls, [(lane.ctx.Chat("default", turn.home, "chat"), turn.submission, turn.text,
                                            text, "fake-lane")])
        row = turn.journal.get(turn.id)
        self.assertEqual((row["lane"], json.loads(row["terminal"])["event"]), ("fast", "run.completed"))
        self.assertEqual(self.gateway.calls, [])
        self.assertEqual(self.store.drafts, {})
        return events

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

    def test_a_fault_while_opening_a_draft_is_a_503_and_leaves_nothing(self):
        with patch.object(drafts, "BUSY", side_effect=RuntimeError("registry fault")):
            self.assertEqual(self.post_draft(), (503, {"error": "Voice drafts are unavailable."}))
        self.assertEqual((self.store.drafts, self.model.calls), ({}, []))
        self.assertEqual(self.post_draft()[0], 202)


def about(words):
    """A reply that names its words, so a draft's text for other words is easy to spot."""
    return ["About %s: " % words.rstrip("?.! "), "go for something warm."]


class DraftAdoption(DraftHarness):
    def test_a_finished_draft_is_adopted_and_answered_at_once(self):
        did, run = self.open_draft()
        self.wait_for(lambda: run.decision() == "fast")
        turn = self.confirm(did, "what should I have for dinner")  # the same words, folded
        self.assertEqual(self.spoken_until_end(turn), [fx.FAST_TEXT])
        self.answered_once(turn, fx.FAST_TEXT)
        self.assertEqual(len(self.model.calls), 1)  # the draft's call answered: no second lean call

    def test_a_draft_mid_stream_pushes_what_it_produced_first_then_the_rest_in_order(self):
        self.model = StepModel()
        did, run = self.open_draft()
        self.wait_for(lambda: len(self.model.calls) == 1)
        call = self.model.call()
        for delta in ("Okay so first, ", "rest a bit. "):
            call.feed.put(delta)
        self.wait_for(lambda: run.held == [("start", None), ("text", "Okay so first, rest a bit. ")])
        turn = self.confirm(did)
        self.wait_for(lambda: len(turn.events) == 2)  # pushed at once, before any new text
        for delta in ("Then eat. ", "Then sleep.", None):
            call.feed.put(delta)
        spoken = self.spoken_until_end(turn)
        self.assertEqual(" ".join(spoken), "Okay so first, rest a bit. Then eat. Then sleep.")
        events = self.answered_once(turn, "Okay so first, rest a bit. Then eat. Then sleep.")
        self.assertEqual([e["delta"] for e in events if e["event"] == "message.delta"],
                         ["Okay so first, rest a bit. ", "Then eat. ", "Then sleep."])
        self.assertEqual(len(self.model.calls), 1)

    def test_a_pending_draft_is_adopted_as_is_and_the_send_waits_for_nothing(self):
        self.model = StepModel()
        did, run = self.open_draft()
        self.wait_for(lambda: len(self.model.calls) == 1)
        start = time.monotonic()
        turn = self.confirm(did)
        self.assertLess(time.monotonic() - start, 0.5)
        self.assertIs(turn.lane_run, run)
        self.assertEqual(turn.events, [])
        for delta in ("Sure, sounds good to me.", None):
            self.model.call().feed.put(delta)
        self.assertEqual(self.spoken_until_end(turn), ["Sure, sounds good to me."])
        self.answered_once(turn, "Sure, sounds good to me.")
        self.assertEqual(len(self.model.calls), 1)

    def handed_off(self, deltas, error):
        self.model.deltas = list(deltas)
        did, run = self.open_draft()
        self.wait_for(lambda: run.decision() in ("handoff", "error"))
        turn = self.confirm(did)
        self.assertEqual(self.spoken_until_end(turn), ["Reply."])
        events = self.events(turn)
        self.assertEqual([(e["event"], e.get("lane")) for e in events if e["event"] == "run.started"],
                         [("run.started", "agent")])
        self.assertEqual(self.submits(), [{"session_id": "chat", "submission_id": turn.submission,
                                           "text": self.WORDS, "voice_turn": True}])
        self.assertEqual((len(self.model.calls), self.sink.calls), (1, []))  # no second lean call, nothing recorded
        self.assertEqual(turn.journal.get(turn.id)["lane"], "handoff")
        self.assertNotIn("AGENT", json.dumps(events) + json.dumps(self.spoken_text()))
        self.assertEqual(turn.latency.lane_fields, ("handoff", error))

    def test_a_handoff_draft_drives_the_agent_turn_at_once_with_one_submit(self):
        self.handed_off(fx.SENTINEL, None)

    def test_a_lane_error_draft_also_goes_straight_to_the_agent(self):
        self.handed_off(fx.EARLY_CLAIM, "action_claim")

    def test_different_words_discard_the_draft_and_its_text_is_never_shown_or_spoken(self):
        self.model = StepModel(reply=about)
        did, run = self.open_draft()
        self.wait_for(lambda: run.decision() == "fast")
        turn = self.confirm(did, "What should I have for lunch?")
        self.assertEqual(self.spoken_until_end(turn), ["About What should I have for lunch: go for something warm."])
        shown = json.dumps(self.events(turn)) + json.dumps(self.spoken_text())
        self.assertNotIn("dinner", shown)
        self.assertEqual([call.words for call in self.model.calls], [self.WORDS, "What should I have for lunch?"])
        self.assertEqual([call[3] for call in self.sink.calls], ["About What should I have for lunch: go for "
                                                                 "something warm."])
        self.assertEqual((run.decision(), self.store.drafts), ("gone", {}))

    def test_an_expired_draft_is_discarded_and_the_send_runs_as_without_one(self):
        self.enterContext(patch.object(drafts, "TTL", 0.3))
        did, run = self.open_draft()
        self.wait_for(lambda: run.decision() == "fast")
        time.sleep(0.35)
        turn = self.confirm(did)
        self.assertEqual(self.spoken_until_end(turn), [fx.FAST_TEXT])
        self.answered_once(turn, fx.FAST_TEXT)
        self.assertEqual(len(self.model.calls), 2)  # the send made its own lean call
        self.assertEqual(run.decision(), "gone")

    def test_a_draft_for_another_chat_or_an_unknown_id_is_not_used(self):
        self.model = StepModel(reply=about)
        did, run = self.open_draft(sid="other")
        self.wait_for(lambda: run.decision() == "fast")
        turn = self.confirm(did)  # same voice session, other chat
        self.spoken_until_end(turn)
        self.assertEqual((run.decision(), len(self.model.calls)), ("gone", 2))
        turn = self.confirm(draft_id(), sid="chat-2")
        self.spoken_until_end(turn)
        self.assertEqual(len(self.model.calls), 3)

    def test_a_send_that_names_no_draft_ends_the_open_one_in_its_chat(self):
        self.model = StepModel(reply=about)
        _, run = self.open_draft()
        self.wait_for(lambda: run.decision() == "fast")
        turn = self.confirm()
        self.spoken_until_end(turn)
        self.assertEqual((run.decision(), len(self.model.calls), self.store.drafts), ("gone", 2, {}))
        typed_draft = self.open_draft(sid="typed")[1]
        typed = self.send_turn({"text": self.WORDS}, sid="typed")  # a typed send ends it too
        self.wait_for(lambda: typed.done)
        self.assertEqual(typed_draft.decision(), "gone")

    def test_no_adoption_when_the_sink_cannot_record_or_the_lane_skips_the_send(self):
        did, run = self.open_draft()
        self.wait_for(lambda: run.decision() == "fast")
        with patch.object(self.sink, "can_record", return_value=False):  # Hermes runs a turn there: `on` = shadow
            turn = self.confirm(did)
            self.assertEqual(self.spoken_until_end(turn), ["Reply."])
        self.assertEqual((run.decision(), len(self.submits()), self.sink.calls), ("gone", 1, []))
        fake = SimpleNamespace(profile="default", sid="chat", text=self.WORDS)
        for reason in ("attachments", "project"):
            self.assertFalse(drafts.matches(run, fake, reason))
        self.assertTrue(drafts.matches(run, fake))

    def test_a_retried_send_returns_the_same_turn_and_answers_once(self):
        did, run = self.open_draft()
        self.wait_for(lambda: run.decision() == "fast")
        submission = uuid4().hex
        turn = self.confirm(did, submission_id=submission)
        self.assertIs(self.confirm(did, submission_id=submission), turn)
        self.spoken_until_end(turn)
        self.assertIs(self.confirm(did, submission_id=submission), turn)
        self.answered_once(turn, fx.FAST_TEXT)
        self.assertEqual(len(self.model.calls), 1)


class DraftMustNever(DraftHarness):
    """The contract's must-never lines for drafts, as tests (docs/voice/CONTRACT.md, v1.4, "Drafts")."""

    def receipt_rows(self):
        path = self.bridge.STATE_DIR / "admissions" / "send-receipts.sqlite3"
        if not path.exists():
            return 0
        import sqlite3
        from contextlib import closing
        with closing(sqlite3.connect(path)) as db:
            return db.execute("SELECT COUNT(*) FROM receipts").fetchone()[0]

    def state_files(self):
        return sorted(str(p.relative_to(self.bridge.STATE_DIR)) for p in self.bridge.STATE_DIR.rglob("*"))

    def test_100_drafts_cancelled_every_way_leave_no_trace(self):
        self.enterContext(patch.object(drafts, "TTL", 0.3))
        self.model = StepModel()
        sessions = [(self.path, self.session)] + [self.create() for _ in range(3)]
        readers = [self.audio_stream] + [self.audio(path) for path, _ in sessions[1:]]
        self.wait_for(lambda: self.fake.warm_count() >= 4)
        speech_before, files_before = len(self.fake.calls), self.state_files()
        made, kinds, seen = 0, ("finished", "midstream", "replaced", "expired", "handoff"), []

        def opened(path, session, words, sid):
            nonlocal made
            status, body = self.post_draft(words, path=path, sid=sid)
            self.assertEqual(status, 202, body)
            made += 1
            run = self.store.drafts[session.id]
            seen.append(run)
            self.wait_for(lambda: self.model.call_for(words) is not None)
            return body["draft_id"], run, self.model.call_for(words)

        round_no = 0
        while made < 100:
            kind = kinds[round_no % len(kinds)]
            for n, (path, session) in enumerate(sessions):
                did, run, call = opened(path, session, "words %d %d" % (round_no, n), "chat-%d" % n)
                if kind == "finished" or (kind == "expired" and n % 2):
                    call.feed.put("Fine, sounds good. ")
                    call.feed.put(None)
                    self.wait_for(lambda: run.decision() == "fast")
                elif kind in ("midstream", "expired"):
                    call.feed.put("Fine, sounds good. ")
                    self.wait_for(lambda: run.held)
                elif kind == "handoff":
                    call.feed.put("<<AGENT>>" if n % 2 else "I've checked your calendar. ")
                    self.wait_for(lambda: run.decision() in ("handoff", "error"))
                elif kind == "replaced":
                    did, newer, _ = opened(path, session, "words %d %d again" % (round_no, n), "chat-%d" % n)
                    self.assertEqual(run.decision(), "gone")
                    self.assertTrue(call.cancel.is_set())
                if kind != "expired":
                    self.assertEqual(self.delete_draft(did, path=path), (200, {"ok": True}))
            if kind == "expired":
                time.sleep(0.35)
                self.store.take(("default", "elsewhere"), None, None, None)  # any visit sweeps finished ones
            round_no += 1
        self.assertGreaterEqual(made, 100)
        self.wait_for(lambda: all(run.decision() == "gone" for run in seen))
        self.wait_for(lambda: self.store.snapshot() == ({}, 0))
        self.wait_for(lambda: all(call.cancel.is_set() for call in self.model.calls))
        self.assertEqual(len(self.model.calls), made)  # one lean call per draft, never more
        for reader in readers:
            self.assert_quiet(reader)
        self.assertEqual(self.gateway.calls, [])
        self.assertEqual((self.sink.calls, self.sink.asked), ([], []))
        self.assertEqual((self.turns.TURNS, self.receipt_rows()), ({}, 0))
        self.assertEqual(self.fake.calls[speech_before:], [])
        self.assertEqual(self.latency_rows(), [])
        self.assertEqual(self.state_files(), files_before)
        self.assertTrue(all(entry[0] == [] for entry in self.history.chats.values()))  # nothing said was learned

    def test_a_drafts_text_is_never_spoken_or_shown_for_changed_words(self):
        self.model = StepModel()
        did, run = self.open_draft("Any dinner idea?")
        self.wait_for(lambda: self.model.call_for("Any dinner idea?") is not None)
        draft_call = self.model.call_for("Any dinner idea?")
        draft_call.feed.put("Pasta with garlic tonight. ")
        self.wait_for(lambda: run.held)  # a whole sentence was ready to speak
        seen, start_on = [], lane._start_on

        def spy(*args):
            seen.append(run.decision())  # the draft, as the send's own lean call is set up
            return start_on(*args)

        with patch.object(lane, "_start_on", spy):
            turn = self.confirm(did, "Any lunch idea?")
        self.assertEqual(seen, ["gone"])
        self.wait_for(lambda: self.model.call_for("Any lunch idea?") is not None)
        self.assertTrue(draft_call.cancel.is_set())
        draft_call.feed.put("More pasta. ")  # whatever the cancelled call still yields goes nowhere
        send_call = self.model.call_for("Any lunch idea?")
        send_call.feed.put("A salad would be nice.")
        send_call.feed.put(None)
        self.assertEqual(self.spoken_until_end(turn), ["A salad would be nice."])
        shown = json.dumps(self.events(turn)) + json.dumps(self.spoken_text()) + repr(self.sink.calls)
        self.assertNotIn("asta", shown)
        self.assertEqual(run.decision(), "gone")

    def test_a_send_is_never_answered_twice(self):
        cases = {"finished": (fx.FAST, "fast"), "claim": (fx.EARLY_CLAIM, "error"),
                 "sentinel": (fx.SENTINEL, "handoff"), "late": (fx.LATE_CLAIM, None), "pending": (None, None)}
        for n, (name, (deltas, decided)) in enumerate(cases.items()):
            with self.subTest(name):
                sid, calls, submits = "c%d" % n, len(self.model.calls), len(self.submits())
                self.model.deltas, self.model.gap = list(deltas or fx.FAST), 0.0 if deltas else 0.1
                did, run = self.open_draft(sid=sid)
                if decided:
                    self.wait_for(lambda: run.decision() == decided)
                turn = self.confirm(did, sid=sid)
                self.spoken_until_end(turn)
                events = self.events(turn)
                self.assertEqual(len([e for e in events if e["event"] in lane_terminal]), 1)
                self.assertEqual(len([e for e in events if e["event"] == "run.started"]), 1)
                self.assertEqual(len(self.model.calls) - calls, 1)  # the draft's lean call, never a second one
                self.assertLessEqual(len(self.submits()) - submits, 1)
                self.assertNotIn("AGENT", json.dumps(events))
        self.assertEqual(len(self.sink.calls), 2)  # the two fast replies (finished, pending); handoffs record nothing

    def test_stop_on_a_turn_that_adopted_a_draft_cancels_it_and_records_nothing(self):
        self.model = StepModel()
        did, run = self.open_draft()
        self.wait_for(lambda: len(self.model.calls) == 1)
        turn = self.confirm(did)  # adopted while pending
        self.assertEqual(self.req("POST", f"/m/turns/{turn.id}/stop", {}), (200, {"ok": True}))
        self.wait_for(lambda: turn.done)
        self.assertTrue(self.model.call(0).cancel.is_set())
        self.assertEqual([e["event"] for e in self.events(turn)], ["run.cancelled"])
        self.assertEqual(self.spoken_until_end(turn), [])
        did, run = self.open_draft(sid="second")
        self.wait_for(lambda: len(self.model.calls) == 2)
        self.model.call(1).feed.put("Okay so first, rest a bit. ")
        self.wait_for(lambda: run.held)
        turn = self.confirm(did, sid="second")  # adopted mid-stream: the held sentence is pushed and spoken
        self.read_spoken(self.audio_stream, turn, "reply", "Okay so first, rest a bit.")
        self.assertEqual(self.req("POST", f"/m/turns/{turn.id}/stop", {}), (200, {"ok": True}))
        self.wait_for(lambda: turn.done)
        events = self.events(turn)
        self.assertEqual([e["event"] for e in events], ["run.started", "message.delta", "run.cancelled"])
        self.assertEqual(events[-1]["output"], "Okay so first, rest a bit. ")
        self.assertEqual((self.sink.calls, self.submits()), ([], []))
        self.assertEqual(json.loads(turn.journal.get(turn.id)["terminal"])["event"], "run.cancelled")

    def test_a_bridge_restart_with_open_drafts_leaves_nothing(self):
        self.model = StepModel()
        self.turns.primary_journal(self.bridge.STATE_DIR / "admissions")  # a running bridge has its journal
        files_before = self.state_files()
        did, hung = self.open_draft(sid="hung")
        path, other = self.create()
        status, body = self.post_draft("Is it ready?", path=path, sid="done")
        self.assertEqual(status, 202)
        self.wait_for(lambda: len(self.model.calls) == 2)
        self.model.call_for("Is it ready?").feed.put("Yes, it is ready now.")
        self.model.call_for("Is it ready?").feed.put(None)
        self.wait_for(lambda: self.store.drafts[other.id].decision() == "fast")
        self.store = drafts.Store()  # the process restarted: memory is all a draft ever had
        self.enterContext(patch.object(drafts, "STORE", self.store))
        self.addCleanup(self.store.clear)
        with self.turns.TURNS_LOCK:
            self.turns.TURNS.clear()
        self.turns.recover_primary(self.bridge.STATE_DIR / "admissions", self.bridge.profile_home, lambda *_: None)
        self.assertEqual((self.turns.TURNS, self.receipt_rows(), self.gateway.calls), ({}, 0, []))
        self.assertEqual(self.state_files(), files_before)
        self.assertEqual((self.sink.calls, self.latency_rows()), ([], []))
        self.model.reply = about  # the send that names the lost draft runs as if it never existed
        turn = self.confirm(did, sid="hung")
        self.assertEqual(self.spoken_until_end(turn), ["About What should I have for dinner: go for something warm."])
        self.assertEqual(len(self.model.calls), 3)
        self.assertEqual(len(self.sink.calls), 1)

    def test_a_restart_after_a_send_adopted_a_draft_never_redrives_it(self):
        self.model = StepModel()
        did, run = self.open_draft()
        self.wait_for(lambda: len(self.model.calls) == 1)
        turn = self.confirm(did)  # adopted while pending; then the process dies
        self.addCleanup(run.stop)  # the dead process's thread: it ends cancelled and never reaches a gateway
        self.assertEqual(turn.journal.get(turn.id)["lane"], "fast")
        with self.turns.TURNS_LOCK:
            self.turns.TURNS.clear()
        self.turns.recover_primary(self.bridge.STATE_DIR / "admissions", self.bridge.profile_home, lambda *_: None)
        restored = self.turns.get_turn(turn.id)
        self.assertTrue(restored.done)
        self.assertEqual([(e["event"], e.get("error")) for e in self.events(restored)],
                         [("run.failed", lane.RESTART_ERROR)])
        self.assertEqual((self.submits(), self.sink.calls), ([], []))


lane_terminal = ("run.completed", "run.failed", "run.cancelled")


class DraftLimits(DraftHarness):
    """A draft's lean call runs on a daemon thread, one per voice session and MAX_IN_FLIGHT across the bridge, and
    nothing a draft does can delay or fail a send."""

    def draft_threads(self, before=()):
        return [t for t in threading.enumerate() if t.name == "voice-draft" and t.ident not in before]

    def test_lean_calls_run_on_daemon_threads_one_per_voice_session(self):
        self.model = StepModel()
        before = {t.ident for t in threading.enumerate()}
        self.open_draft("First words")
        self.wait_for(lambda: len(self.model.calls) == 1)
        threads = self.draft_threads(before)
        self.assertEqual(len(threads), 1)
        self.assertTrue(all(t.daemon for t in threads))
        self.assertTrue(all(t.daemon for t in threading.enumerate() if t.name == "voice-lane-call"))
        self.open_draft("First words and more")  # replaces the first: its thread ends at once
        self.wait_for(lambda: len(self.model.calls) == 2)
        self.wait_for(lambda: len(self.draft_threads(before)) == 1)
        self.assertEqual(self.store.snapshot()[1], 1)

    def test_a_fifth_draft_in_flight_across_the_bridge_gets_409(self):
        self.model = StepModel()
        sessions = [(self.path, self.session)] + [self.create() for _ in range(drafts.MAX_IN_FLIGHT)]
        for n, (path, _) in enumerate(sessions[:-1]):
            self.assertEqual(self.post_draft("words %d" % n, path=path, sid="c%d" % n)[0], 202)
        path, last = sessions[-1]
        self.assertEqual(self.post_draft("one more", path=path, sid="c9"), (409, {"error": "Too many drafts at once."}))
        self.assertNotIn(last.id, self.store.drafts)
        self.wait_for(lambda: len(self.model.calls) == drafts.MAX_IN_FLIGHT)
        first = self.model.call_for("words 0")
        first.feed.put("Fine, sounds good.")
        first.feed.put(None)  # its lean call ends: the draft stays open but no longer counts
        self.wait_for(lambda: self.store.snapshot()[1] == drafts.MAX_IN_FLIGHT - 1)
        self.assertEqual(self.post_draft("one more", path=path, sid="c9")[0], 202)
        self.assertEqual(self.post_draft("another", path=sessions[1][0], sid="c1")[0], 202)  # a replacement fits
        self.assertEqual(self.store.snapshot()[1], drafts.MAX_IN_FLIGHT)
        status, _ = self.post_draft("too many", path=sessions[0][0], sid="c0")  # replaces a finished one: still 4
        self.assertEqual(status, 409)
        self.assertEqual(self.delete_draft(self.store.drafts[last.id].id, path=path), (200, {"ok": True}))
        self.assertEqual(self.post_draft("fits now", path=sessions[0][0], sid="c0")[0], 202)

    def test_a_hanging_lean_model_never_delays_a_202_or_a_send(self):
        self.model.hang = True
        self.enterContext(patch.object(lane, "DECISION_TIMEOUT", 1.0))
        start = time.monotonic()
        did, run = self.open_draft()
        self.assertLess(time.monotonic() - start, 0.5)
        self.assertTrue(self.model.started.wait(2))
        start = time.monotonic()
        turn = self.confirm(did)  # adopted while the model hangs
        self.assertLess(time.monotonic() - start, 0.5)
        others = [self.open_draft("Other words %d" % n, sid="o%d" % n, path=self.create()[0])[1] for n in range(3)]
        start = time.monotonic()
        other = self.send_turn({"text": "typed while drafts hang"}, sid="typed")
        self.assertLess(time.monotonic() - start, 0.5)
        self.wait_for(lambda: other.done)
        self.assertEqual(self.spoken_until_end(turn), ["Reply."])  # the draft's timeout handed it to the agent
        self.assertEqual([e.get("lane") for e in self.events(turn) if e["event"] == "run.started"], ["agent"])
        self.assertEqual(turn.latency.lane_fields, ("handoff", "timeout"))
        self.assertEqual(len(self.submits()), 2)
        self.wait_for(lambda: all(o.decision() == "error" for o in others))  # each hung draft timed out on its own

    def test_a_fault_in_the_draft_code_never_fails_a_send(self):
        did, run = self.open_draft()
        self.wait_for(lambda: run.decision() == "fast")
        with patch.object(self.store, "take", side_effect=RuntimeError("store fault")):
            turn = self.confirm(did)
        self.assertEqual(self.spoken_until_end(turn), [fx.FAST_TEXT])  # its own lean call answered it
        self.assertEqual(len(self.model.calls), 2)
        did, run = self.open_draft(sid="second")
        self.wait_for(lambda: run.decision() == "fast")
        with patch.object(drafts.DraftRun, "adopt", side_effect=RuntimeError("adopt fault")):
            turn = self.confirm(did, sid="second")
        self.assertEqual(self.spoken_until_end(turn), [fx.FAST_TEXT])
        self.assertEqual((len(self.model.calls), len(self.sink.calls)), (4, 2))
        self.assertEqual(run.decision(), "gone")


class DraftLatency(DraftHarness):
    """The latency row's `draft` and `draft_lead_ms` (numbers and fixed labels only) and the reader's columns."""

    def row_for(self, turn, n):
        self.spoken_until_end(turn)
        self.wait_for(lambda: len(self.latency_rows()) == n)
        return self.latency_rows()[-1]

    def test_a_used_draft_says_used_with_how_far_ahead_its_lean_call_started(self):
        did, run = self.open_draft()
        self.wait_for(lambda: run.decision() == "fast")
        time.sleep(0.15)
        row = self.row_for(self.confirm(did), 1)
        self.assertEqual((row["draft"], row["lane"], row["lane_recorded"]), ("used", "fast", "yes"))
        self.assertGreaterEqual(row["draft_lead_ms"], 150)
        self.assertLess(row["draft_lead_ms"], 3000)
        self.assertEqual(row["ms"]["lane_first_text"], 0)  # the reply's first text was ready before the send
        self.model.deltas = list(fx.SENTINEL)
        did, run = self.open_draft(sid="task")
        self.wait_for(lambda: run.decision() == "handoff")
        row = self.row_for(self.confirm(did, sid="task"), 2)
        self.assertEqual((row["draft"], row["lane"], row.get("lane_error")), ("used", "handoff", None))
        self.assertIsInstance(row["draft_lead_ms"], int)
        raw = (self.bridge.STATE_DIR / "diagnostics" / "voice-latency.jsonl").read_text()
        for content in ("dinner", "chicken", "default", "chat", did):
            self.assertNotIn(content, raw)

    def test_mismatch_none_and_no_field_while_drafts_are_off(self):
        did, run = self.open_draft()
        self.wait_for(lambda: run.decision() == "fast")
        row = self.row_for(self.confirm(did, "Something else entirely"), 1)
        self.assertEqual((row["draft"], row["lane"]), ("mismatch", "fast"))
        self.assertNotIn("draft_lead_ms", row)
        row = self.row_for(self.confirm(sid="plain"), 2)
        self.assertEqual(row["draft"], "none")
        row = self.row_for(self.confirm(draft_id(), sid="unknown"), 3)
        self.assertEqual(row["draft"], "mismatch")
        with patch.dict(os.environ, {lane.MODE_ENV: "shadow"}):
            row = self.row_for(self.confirm(draft_id(), sid="shadow"), 4)
        self.assertNotIn("draft", row)
        with patch.dict(os.environ, {lane.MODE_ENV: "off"}):
            row = self.row_for(self.confirm(sid="off"), 5)
        self.assertFalse({"draft", "draft_lead_ms", "lane"} & set(row))

    def test_the_reader_table_has_lane_and_draft_columns(self):
        import bridge_diagnostics as diag
        base = {"v": 1, "started_at": "2026-12-20T10:00:00.000Z", "tools": 0, "ms": {"request_received": 0}}
        rows = [{**base, "lane": "fast", "draft": "used", "draft_lead_ms": 650},
                {**base, "lane": "handoff", "draft": "mismatch"}, {**base, "lane": "agent", "draft": "none"},
                {**base}, {**base, "lane": "<script>", "draft": "used", "draft_lead_ms": "650"}]
        out = diag.render_latency(rows)
        head, *lines = out.splitlines()[2:8]
        self.assertEqual(head.split()[-6:], ["warm", "lane", "draft", "tools", "sent_ms", "hold_ms"])
        cells = [re.split(r"\s{2,}", line.strip())[-5:-3] for line in lines]  # columns are 2+ spaces apart
        self.assertEqual(cells, [["fast", "used 650"], ["handoff", "mismatch"], ["agent", "none"], ["-", "-"],
                                 ["-", "used"]])
        self.assertNotIn("<script>", out)


if __name__ == "__main__":
    unittest.main()
