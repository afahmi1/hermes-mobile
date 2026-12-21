"""The fast voice lane's recording sink (Bridge/bridge_lane_sink.py) against a real temp state.db made through Hermes's
own SessionDB. Skips, saying why, when Hermes cannot be imported by this interpreter (use Hermes's venv:
`source Bridge/hermes-python.sh && hermes_python`). Every Hermes side effect stays in the test's temp home."""
import _isolation  # noqa: F401
import asyncio
import io
import json
import os
import tempfile
import unittest
import warnings
from contextlib import closing, contextmanager, redirect_stdout
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from uuid import uuid4

from test_voice_lane import LaneHarness  # first: the voice harness puts Bridge/ on the path
from test_voice_turns import Gateway

import bridge_lane as lane
import bridge_lane_context as ctx
import bridge_lane_sink as sinks
import voice_lane_fixtures as fx

try:
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", DeprecationWarning)
        from hermes_state import SessionDB
        import persistence_assembly  # noqa: F401
    NO_HERMES = None
except Exception as exc:  # not Hermes's interpreter
    SessionDB, NO_HERMES = None, "Hermes's storage cannot be imported here (%s: %s)" % (type(exc).__name__, exc)

WORDS, REPLY = "What should I have for dinner?", fx.FAST_TEXT


def session_db(home, **kw):
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", DeprecationWarning)
        return SessionDB(Path(home) / "state.db", **kw)


def make_chat(home, sid="chat"):
    """The chat as the gateway leaves it: a session row and one earlier exchange."""
    with closing(session_db(home)) as db:
        db.create_session(sid, source="cli")
        db.append_message(sid, "user", "hello there")
        db.append_message(sid, "assistant", "Hi. What's up?")


def stored(home, sid="chat"):
    with closing(session_db(home, read_only=True)) as db:
        return [(r["role"], r["content"], r.get("message_uid"), r.get("display_metadata"))
                for r in db.get_messages(sid)]


def live_leases(home):
    with sinks.hermes_store(home) as store:
        return list(store.coordination.list_active_turn_lease_ids())


class FailingMessages:
    def __init__(self, inner):
        self.inner = inner

    def __getattr__(self, name):
        return getattr(self.inner, name)

    def append_batch(self, *args, **kwargs):
        raise OSError("disk I/O error")


class FailingStore:
    def __init__(self, store):
        self.store = store
        self.messages = FailingMessages(store.messages)

    def __getattr__(self, name):
        return getattr(self.store, name)


@contextmanager
def failing_opener(home):
    with sinks.hermes_store(home) as store:
        yield FailingStore(store)


@unittest.skipIf(NO_HERMES is not None, NO_HERMES or "")
class SinkOnStateDB(unittest.TestCase):
    def setUp(self):
        self.home = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(patch.dict(os.environ, HERMES_HOME=self.home))  # Hermes's own side effects stay here
        make_chat(self.home)
        self.busy = False
        self.sink = sinks.SessionExchangeSink(bridge_busy=lambda profile, sid, submission: self.busy)
        self.chat = ctx.Chat("default", self.home, "chat")
        self.before = stored(self.home)

    def record(self, submission="s1", sink=None):
        return (sink or self.sink).record(self.chat, submission, WORDS, REPLY, "fake-lane")

    def test_the_pair_is_written_in_order_marked_and_the_lease_released(self):
        self.assertTrue(self.sink.can_record(self.chat, "s1"))
        self.assertTrue(self.record())
        meta = {"voice_lane": "fast", "model": "fake-lane"}
        self.assertEqual(stored(self.home)[2:], [("user", WORDS, "voice-lane-s1-user", meta),
                                                 ("assistant", REPLY, "voice-lane-s1-reply", meta)])
        self.assertEqual(stored(self.home)[:2], self.before)
        self.assertEqual(live_leases(self.home), [])
        with closing(session_db(self.home, read_only=True)) as db:
            self.assertEqual(db.get_session("chat")["message_count"], 4)

    def test_a_retry_with_the_same_submission_writes_nothing_new(self):
        self.assertTrue(self.record())
        self.assertTrue(self.record())  # the pair is there: recorded, nothing written
        self.assertEqual(len(stored(self.home)), 4)
        self.assertTrue(self.record("s2"))  # another send is another pair
        self.assertEqual([row[2] for row in stored(self.home)[4:]], ["voice-lane-s2-user", "voice-lane-s2-reply"])

    def test_a_busy_chat_writes_nothing(self):
        self.busy = True  # the bridge runs another turn in the chat
        self.assertFalse(self.sink.can_record(self.chat, "s1"))
        self.assertFalse(self.record())
        self.busy = False
        self.assertTrue(self.sink.can_record(self.chat, "s1"))  # the bridge's turn alone said no
        with sinks.hermes_store(self.home) as store:  # an agent turn holds the chat's turn lease
            holder = "pid=%d:turn=desktop" % os.getpid()
            self.assertTrue(store.coordination.try_acquire_turn_lease(session_id="chat", holder=holder, ttl_seconds=60))
            try:
                self.assertFalse(self.sink.can_record(self.chat, "s1"))
                self.assertFalse(self.record())
            finally:
                store.coordination.release_turn_lease(session_id="chat", holder=holder)
            self.assertTrue(self.sink.can_record(self.chat, "s1"))  # the lease alone said no
            epoch = store.runtime.begin_epoch(instance_id="test:desktop")  # a queued desktop message
            queued, _ = store.admissions.admit(epoch=epoch, principal_id="desktop", session_id="chat", request_id="r1",
                                               payload={"text": "queued words"})
        self.assertFalse(self.sink.can_record(self.chat, "s1"))
        self.assertFalse(self.record())
        self.assertEqual(stored(self.home), self.before)
        with sinks.hermes_store(self.home) as store:
            store.admissions.cancel(epoch=epoch, admission_id=queued.admission_id)
        self.assertTrue(self.sink.can_record(self.chat, "s1"))  # the queued message alone said no

    def test_a_missing_chat_or_state_db_records_nothing_and_creates_nothing(self):
        self.assertFalse(self.sink.can_record(ctx.Chat("default", self.home, "nope"), "s1"))
        self.assertFalse(self.sink.record(ctx.Chat("default", self.home, "nope"), "s1", WORDS, REPLY, "m"))
        with tempfile.TemporaryDirectory() as empty:
            chat = ctx.Chat("default", empty, "chat")
            self.assertFalse(self.sink.can_record(chat, "s1"))
            self.assertFalse(self.sink.record(chat, "s1", WORDS, REPLY, "m"))
            self.assertEqual(os.listdir(empty), [])
        for words, reply, submission in (("", REPLY, "s1"), (WORDS, "  ", "s1"), (WORDS, REPLY, None)):
            self.assertFalse(self.sink.record(self.chat, submission, words, reply, "m"))
        self.assertEqual(stored(self.home), self.before)

    def test_a_write_failure_returns_false_writes_nothing_and_frees_the_chat(self):
        failing = sinks.SessionExchangeSink(opener=failing_opener)
        self.assertFalse(self.record(sink=failing))
        self.assertEqual(stored(self.home), self.before)
        self.assertEqual(live_leases(self.home), [])

        @contextmanager
        def broken(home):
            raise OSError("database is locked")
            yield
        self.assertFalse(sinks.SessionExchangeSink(opener=broken, reader=broken).can_record(self.chat))
        self.assertFalse(self.record(sink=sinks.SessionExchangeSink(opener=broken)))
        self.assertTrue(self.record())  # nothing was left behind: the next write goes through
        self.assertEqual(len(stored(self.home)), 4)

    def test_a_recorded_pair_can_be_listed_and_taken_out_by_hand(self):
        self.assertTrue(self.record("s1"))
        with closing(session_db(self.home)) as db:  # a later exchange: the pair is buried
            db.append_message("chat", "user", "later words")
            db.append_message("chat", "assistant", "Later reply.")
        self.assertEqual(sinks.pairs(self.home, "chat"), [("s1", WORDS, REPLY)])
        with sinks.hermes_store(self.home) as store:  # an agent turn holds the chat: hands off
            holder = "pid=%d:turn=desktop" % os.getpid()
            self.assertTrue(store.coordination.try_acquire_turn_lease(session_id="chat", holder=holder, ttl_seconds=60))
            try:
                self.assertIsNone(sinks.remove(self.home, "chat", "s1"))
            finally:
                store.coordination.release_turn_lease(session_id="chat", holder=holder)
        self.assertEqual(len(stored(self.home)), 6)
        out = io.StringIO()
        with redirect_stdout(out):
            self.assertEqual(sinks.main(["list", "chat", "--home", self.home]), 0)
            self.assertEqual(sinks.main(["remove", "chat", "s1", "--home", self.home]), 0)
            self.assertEqual(sinks.main(["remove", "chat", "s1", "--home", self.home]), 0)
        self.assertEqual(out.getvalue().splitlines(), ["s1\t%s\t%s" % (WORDS, REPLY), "took out 2 row(s)",
                                                       "took out 0 row(s)"])
        self.assertEqual([row[:2] for row in stored(self.home)],
                         [row[:2] for row in self.before] + [("user", "later words"), ("assistant", "Later reply.")])
        self.assertEqual(sinks.pairs(self.home, "chat"), [])
        self.assertEqual(live_leases(self.home), [])


class RecordSetting(unittest.TestCase):
    def test_only_1_installs_the_recording_sink_and_the_default_still_refuses(self):
        chat = ctx.Chat("default", "/nowhere", "chat")
        for value in (None, "", "0", "true", "yes", "on", " 2"):
            holder = SimpleNamespace(SINK=lane.ExchangeSink())
            self.assertIsNone(sinks.install(holder, None, {} if value is None else {sinks.RECORD_ENV: value}))
            self.assertIs(type(holder.SINK), lane.ExchangeSink, value)
            self.assertFalse(holder.SINK.can_record(chat, "s1"))
            self.assertFalse(holder.SINK.record(chat, "s1", WORDS, REPLY, "m"))
            self.assertIsNone(sinks.prewarm({} if value is None else {sinks.RECORD_ENV: value, lane.MODE_ENV: "on"}))
        holder = SimpleNamespace(SINK=lane.ExchangeSink())
        self.assertIsInstance(sinks.install(holder, None, {sinks.RECORD_ENV: "1"}), sinks.SessionExchangeSink)
        self.assertIsInstance(holder.SINK, sinks.SessionExchangeSink)


class SpySink(sinks.SessionExchangeSink):
    """The real sink, counting its record calls."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.records = []

    def record(self, chat, submission_id, user_text, reply_text, model):
        self.records.append((chat.sid, submission_id, user_text, reply_text))
        return super().record(chat, submission_id, user_text, reply_text, model)


@unittest.skipIf(NO_HERMES is not None, NO_HERMES or "")
class LaneOnRecording(LaneHarness):
    """Mode `on` with the real sink, the fake gateway, fake speech and a real temp state.db in the harness's home."""

    mode = "on"

    def setUp(self):
        super().setUp()
        self.home = str(self.bridge.HERMES)
        self.enterContext(patch.dict(os.environ, HERMES_HOME=self.home))
        make_chat(self.home)
        self.before = stored(self.home)
        self.sink = SpySink(bridge_busy=self.turns.lane_chat_busy)
        self.enterContext(patch.object(lane, "SINK", self.sink))
        self.path, self.session = self.create()
        self.audio_stream = self.audio(self.path)

    def lane_turn(self, deltas):
        self.model.deltas = list(deltas)
        return self.send_turn({"voice": {"session": self.session.id}})

    def finish(self, turn, *spoken):
        for i, text in enumerate(spoken):
            self.read_spoken(self.audio_stream, turn, "reply", text, index=i)
        self.assertEqual(self.next_live(self.audio_stream), (1, {"type": "turn_end", "turn_id": turn.id}))
        self.wait_for(lambda: turn.done)
        return self.events(turn)

    def page(self):
        raw = self.bridge.native_timeline_page("default", "chat", 50, 0, True)
        return raw.decode() if isinstance(raw, bytes) else json.dumps(raw)

    def test_a_fast_reply_is_recorded_once_and_the_phone_page_shows_both_rows_once(self):
        turn = self.lane_turn(fx.FAST)
        events = self.finish(turn, fx.FAST_TEXT)
        self.assertEqual([e["event"] for e in events], ["run.started", "message.delta", "run.completed"])
        self.assertEqual(self.sink.records, [("chat", turn.submission, WORDS, fx.FAST_TEXT)])
        uid_user, uid_reply = sinks.uids(turn.submission)
        meta = {"voice_lane": "fast", "model": "fake-lane"}
        self.assertEqual(stored(self.home), self.before + [("user", WORDS, uid_user, meta),
                                                           ("assistant", fx.FAST_TEXT, uid_reply, meta)])
        self.assertTrue(turn.lane_recorded)
        self.assertEqual((self.one_row()["lane"], self.one_row()["lane_recorded"]), ("fast", "yes"))
        page = self.page()
        self.assertTrue(self.bridge.NATIVE_INBOX)
        self.assertEqual((page.count(WORDS), page.count(fx.FAST_TEXT)), (1, 1))
        self.assertLess(page.index("Hi. What's up?"), page.index(WORDS))
        self.assertLess(page.index(WORDS), page.index(fx.FAST_TEXT))
        self.assertEqual(self.gateway.calls, [])  # no gateway connection: no prompt.submit, no RPC

    def test_a_failed_write_returns_no_and_the_turn_still_completes(self):
        failing = SpySink(bridge_busy=self.turns.lane_chat_busy, opener=failing_opener)
        with patch.object(lane, "SINK", failing):
            turn = self.lane_turn(fx.FAST)
            events = self.finish(turn, fx.FAST_TEXT)
        self.assertEqual([e["event"] for e in events], ["run.started", "message.delta", "run.completed"])
        self.assertEqual(events[-1]["output"], fx.FAST_TEXT)
        self.assertEqual(len(failing.records), 1)
        self.assertEqual(stored(self.home), self.before)
        self.assertFalse(turn.lane_recorded)
        self.assertEqual(self.one_row()["lane_recorded"], "no")
        self.assertEqual(self.history.chats[("default", "chat")][0][-1], ctx.Exchange(WORDS, fx.FAST_TEXT, ()))
        self.assertEqual(live_leases(self.home), [])

    def test_a_handed_off_turn_never_calls_the_sink(self):
        for deltas, spoken in ((fx.SENTINEL, ()), (fx.EARLY_CLAIM, ()), (fx.LATE_CLAIM, ("Sure, sounds good to me.",))):
            turn = self.lane_turn(deltas)
            self.finish(turn, *spoken, "Reply.")
            self.assertEqual(self.sink.records, [], deltas)
            self.assertEqual(turn.journal.get(turn.id)["lane"], "handoff")
        self.assertEqual(len(self.submits()), 3)
        self.assertEqual(stored(self.home), self.before)  # the agent turn writes its own rows (in Hermes)
        self.assertNotIn("lane_recorded", self.latency_rows()[-1])

    def test_stop_during_a_fast_reply_never_calls_the_sink(self):
        self.model.hang = True
        turn = self.lane_turn([])
        self.assertTrue(self.model.started.wait(2))
        self.assertEqual(self.req("POST", f"/m/turns/{turn.id}/stop", {}), (200, {"ok": True}))
        self.wait_for(lambda: turn.done)
        self.assertEqual([e["event"] for e in self.events(turn)], ["run.cancelled"])
        self.assertEqual((self.sink.records, self.submits()), ([], []))
        self.assertEqual(stored(self.home), self.before)

    def test_stop_after_a_spoken_sentence_never_calls_the_sink(self):
        self.model.gap = 0.3
        turn = self.lane_turn(["Okay so first, ", "rest a bit. ", "Then eat. ", "Then sleep."])
        self.read_spoken(self.audio_stream, turn, "reply", "Okay so first, rest a bit.")
        self.assertEqual(self.req("POST", f"/m/turns/{turn.id}/stop", {}), (200, {"ok": True}))
        self.wait_for(lambda: turn.done)
        self.assertEqual(self.events(turn)[-1]["event"], "run.cancelled")
        self.assertEqual((self.sink.records, self.submits()), ([], []))
        self.assertEqual(stored(self.home), self.before)

    def test_a_stall_after_a_spoken_sentence_ends_there_and_records_what_was_said(self):
        class Stalls(lane.FakeLaneModel):
            def stream(self, system, messages, cancel):
                self.started.set()
                yield "Okay so first, rest a bit. "
                yield "Then eat"
                cancel.wait(5)  # no more text and no end: a stall

        self.model = Stalls()
        self.enterContext(patch.object(lane, "STALL_TIMEOUT", 0.3))
        turn = self.lane_turn([])
        events = self.finish(turn, "Okay so first, rest a bit.")
        self.assertEqual(events[-1]["event"], "run.completed")
        said = events[-1]["output"]
        self.assertEqual(said.strip(), "Okay so first, rest a bit.")
        self.assertEqual(self.sink.records, [("chat", turn.submission, WORDS, said)])
        self.assertEqual([row[:2] for row in stored(self.home)][-2:], [("user", WORDS), ("assistant", said.strip())])
        self.assertEqual({k: self.one_row().get(k) for k in ("lane", "lane_error", "lane_recorded")},
                         {"lane": "fast", "lane_error": "timeout", "lane_recorded": "yes"})

    def test_with_the_setting_unset_the_bridge_kept_the_default_sink(self):
        if sinks.enabled():
            self.skipTest("HERMES_MOBILE_VOICE_LANE_RECORD=1 is set in this environment")
        installed = self.bridge.turns.bridge_lane
        with patch.object(lane, "SINK", lane.ExchangeSink()):  # what the bridge's import wired, unpatched
            self.bridge.bridge_lane_sink.install(installed, self.turns.lane_chat_busy)
            self.assertIs(type(lane.SINK), lane.ExchangeSink)
            self.assertFalse(lane.SINK.can_record(ctx.Chat("default", self.home, "chat"), "s1"))
