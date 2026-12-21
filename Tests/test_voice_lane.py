"""Fast voice lane (contract v1.4) on the real bridge handler, with the fake gateway, fake speech and a fake model."""
import _isolation  # noqa: F401
import asyncio
import json
import os
import re
import stat
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch
from uuid import uuid4

from test_voice_http import Clock, VoiceHTTPHarness, voice
from test_voice_turns import Gateway, complete, gateway_event

import bridge_lane as lane
import bridge_lane_context as ctx
import voice_lane_fixtures as fx

LANE_ENV = (lane.MODE_ENV, lane.PROVIDER_ENV, lane.MODEL_ENV)


class LaneHarness(VoiceHTTPHarness):
    """The VoiceTurns setup (fake gateway, fake speech, temp state), plus a fake lean model and a clean lane."""

    mode = "off"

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
        self.model = lane.FakeLaneModel(["Sure, ", "chicken and rice ", "sounds great tonight."])
        self.built = []

        def factory(provider, model):
            self.built.append((provider, model))
            return self.model

        self.enterContext(patch.object(lane, "MODEL_FACTORY", factory))
        self.enterContext(patch.object(lane, "_MODELS", {}))
        self.enterContext(patch.object(lane, "BACKOFF", lane.Backoff(self.clock)))
        self.enterContext(patch.object(lane, "SLOTS", lane.Slots()))
        self.enterContext(patch.object(lane, "WATCH_POLL", 0.01))
        self.transcript = []
        self.history = ctx.History(lambda *_: list(self.transcript))
        self.enterContext(patch.object(ctx, "HISTORY", self.history))
        env = {key: "" for key in LANE_ENV}
        env.update({lane.MODE_ENV: self.mode, lane.PROVIDER_ENV: "fake", lane.MODEL_ENV: "fake-lane"})
        self.enterContext(patch.dict(os.environ, env))

    def send_turn(self, data=None, *, sid="chat", who="phone", action="send-once"):
        body = {"text": "What should I have for dinner?", **(data or {})}
        if action == "send-once":
            body.setdefault("submission_id", uuid4().hex)
        status, response = self.req("POST", f"/m/chat/default/{sid}/{action}", body, who)
        self.assertEqual(status, 202, response)
        return self.turns.get_turn(response["turn_id"])

    def voice_turn(self, session, **extra):
        return self.send_turn({"voice": {"session": session.id}, **extra})

    def read_spoken(self, audio, turn, kind, text, *, index=0):
        frame_type, info = self.next_live(audio)
        self.assertEqual(frame_type, 1)
        self.assertEqual(info, {"type": "sentence_start", "index": index, "kind": kind, "turn_id": turn.id,
                                "spoken": text, "utterance_id": info["utterance_id"]})
        self.next_live(audio)  # its PCM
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

    def spoken_text(self):
        """Every text the bridge sent to the speech service, in order."""
        return [body.get("delta") for method, path, body in self.fake.calls
                if method == "POST" and path.endswith("/text") and body.get("delta")]


class LaneOff(LaneHarness):
    mode = "off"

    def test_off_is_v13_and_builds_no_lean_client(self):
        path, session = self.create()
        audio = self.audio(path)
        turn = self.voice_turn(session)
        self.read_spoken(audio, turn, "reply", "Reply.")
        self.assertEqual(self.next_live(audio), (1, {"type": "turn_end", "turn_id": turn.id}))
        self.wait_for(lambda: turn.done)
        self.assertEqual(self.submits(), [{"session_id": "chat", "submission_id": turn.submission,
                                           "text": "What should I have for dinner?", "voice_turn": True}])
        started = [e for e in self.events(turn) if e["event"] == "run.started"]
        self.assertEqual(len(started), 1)
        self.assertNotIn("lane", started[0])
        row = self.one_row()
        self.assertNotIn("lane", row)
        self.assertNotIn("lane_error", row)
        self.assertNotIn("lane_first_text", row["ms"])
        self.assertEqual((self.built, self.model.calls), ([], []))
        self.assertFalse((self.bridge.STATE_DIR / "voice-lane-shadow.jsonl").exists())

    def test_unknown_mode_reads_as_off(self):
        for raw in ("", "ON ", "Shadow", "fast", "1"):
            expect = raw.strip().lower() if raw.strip().lower() in lane.MODES else "off"
            self.assertEqual(lane.settings({lane.MODE_ENV: raw}).mode, expect)
        self.assertFalse(lane.settings({lane.MODE_ENV: "shadow"}).ready)  # no explicit route: no lean call
        self.assertTrue(lane.settings({lane.MODE_ENV: "on", lane.PROVIDER_ENV: "anthropic",
                                       lane.MODEL_ENV: "claude-sonnet-5-5"}).ready)


def rows(*items):
    out = []
    for item in items:
        role, content = item[0], item[1]
        row = {"role": role, "content": content}
        if len(item) > 2:
            row.update(item[2])
        out.append(row)
    return out


class LaneContext(unittest.TestCase):
    def test_prompt_is_about_400_tokens_spoken_style_with_the_handoff_rule(self):
        prompt = ctx.system_prompt(lane.SENTINEL)
        self.assertTrue(350 <= ctx.tokens(prompt) <= 500, ctx.tokens(prompt))
        self.assertIn("reply with exactly <<AGENT>> and nothing else", prompt)
        for rule in ("one to three short sentences", "No markdown", "Never read out URLs", "Start with the answer",
                     "details are in the chat", "Never pretend"):
            self.assertIn(rule, prompt)

    def test_rows_become_exchanges_with_tool_activity_on_one_line(self):
        history = rows(("session_meta", "x"), ("user", "hey there"), ("assistant", "Hey. What's up?"),
                       ("user", [{"type": "text", "text": "check the build log"}]),
                       ("assistant", "", {"tool_calls": [{"function": {"name": "terminal", "arguments": "{}"}}]}),
                       ("tool", "exit 1, 4000 lines of output", {"tool_name": "terminal"}),
                       ("assistant", "Let me look closer.", {"tool_calls": [{"function": {"name": "read_file"}}]}),
                       ("tool", "file body", {"tool_name": "read_file"}),
                       ("assistant", "It failed on step three."),
                       ("user", "and now?"), ("user", "also the tests"))
        exchanges = ctx.parse_rows(history)
        self.assertEqual(exchanges, [ctx.Exchange("hey there", "Hey. What's up?", ()),
                                     ctx.Exchange("check the build log", "It failed on step three.",
                                                  ("terminal", "read_file")),
                                     ctx.Exchange("and now?\nalso the tests", "", ())])
        messages = ctx.render(exchanges, "what was the error")
        self.assertEqual(messages, [
            {"role": "user", "content": "hey there"}, {"role": "assistant", "content": "Hey. What's up?"},
            {"role": "user", "content": "check the build log"},
            {"role": "assistant", "content": "[did: read_file, terminal]\nIt failed on step three."},
            {"role": "user", "content": "what was the error"}])
        self.assertNotIn("4000 lines", json.dumps(messages))

    def test_history_keeps_the_last_eight_exchanges_under_the_token_cap(self):
        many = [ctx.Exchange("question %d" % n, "answer %d" % n, ()) for n in range(12)]
        messages = ctx.render(many, "next")
        self.assertEqual(len(messages), 17)
        self.assertEqual(messages[0]["content"], "question 4")
        big = [ctx.Exchange("q%d " % n + "x" * 2000, "a%d " % n + "y" * 2000, ()) for n in range(8)]
        messages = ctx.render(big, "next")
        self.assertLessEqual(sum(ctx.tokens(m["content"]) for m in messages[:-1]), ctx.MAX_TOKENS)
        self.assertLess(len(messages) - 1, 16)
        self.assertTrue(messages[-2]["content"].startswith("a7 "))
        self.assertTrue(all(len(m["content"]) <= ctx.MAX_MESSAGE_CHARS + 2 for m in messages))

    def test_seeds_once_records_bridge_turns_and_reseeds_after_a_pause(self):
        reads = []
        clock = Clock()

        def reader(profile, home, sid):
            reads.append((profile, sid))
            return rows(("user", "earlier"), ("assistant", "Earlier answer."))

        history = ctx.History(reader, clock)
        chat = ctx.Chat("default", "/nowhere", "chat")
        self.assertEqual(history.exchanges(chat), [ctx.Exchange("earlier", "Earlier answer.", ())])
        history.record(chat, "new words", "New reply.", ("web_search",))
        self.assertEqual(len(reads), 1)
        self.assertEqual(history.exchanges(chat)[-1], ctx.Exchange("new words", "New reply.", ("web_search",)))
        clock.now += ctx.RESEED_SECONDS + 1
        history.exchanges(chat)
        self.assertEqual(len(reads), 2)
        other = ctx.Chat("default", "/nowhere", "unseen")
        history.record(other, "a", "b")  # not seeded yet: its transcript is read on first use instead
        self.assertNotIn(("default", "unseen"), history.chats)
        failing = ctx.History(lambda *_: (_ for _ in ()).throw(OSError("locked")), clock)
        self.assertEqual(failing.messages(chat, "hi"), [{"role": "user", "content": "hi"}])

    def test_the_bridge_seed_reads_a_temp_state_db_without_writing_it(self):
        try:
            from hermes_state import SessionDB
        except ImportError:
            self.skipTest("Hermes's SessionDB is not importable here")
        import hashlib
        import tempfile
        from contextlib import closing
        from pathlib import Path
        import hermes_mobile_bridge as bridge
        if not bridge.NATIVE_INBOX:
            self.skipTest("this Hermes has no native transcript reader")
        with tempfile.TemporaryDirectory() as home:
            with closing(SessionDB(Path(home) / "state.db")) as db:
                db.create_session("chat", source="cli")
                db.append_message("chat", "user", "what's on the build")
                db.append_message("chat", "assistant", "", tool_calls=[{"id": "c1", "type": "function",
                                  "function": {"name": "terminal", "arguments": "{}"}}])
                db.append_message("chat", "tool", "ok", tool_name="terminal", tool_call_id="c1")
                db.append_message("chat", "assistant", "The build is green.")
            def snapshot():
                # A WAL reader may create the -shm index (and an empty -wal): SQLite's own read machinery, the same
                # for the bridge's transcript pages. The data must not change and no write may be pending.
                files = {p.name: p for p in Path(home).rglob("*") if p.is_file()}
                wal = files.get("state.db-wal")
                self.assertTrue(wal is None or wal.stat().st_size == 0)
                return {name: hashlib.sha256(p.read_bytes()).hexdigest() for name, p in files.items()
                        if not name.endswith(("-shm", "-wal"))}

            before = snapshot()
            found = ctx.parse_rows(bridge.lane_history_rows("default", home, "chat"))
            after = snapshot()
        self.assertEqual(found, [ctx.Exchange("what's on the build", "The build is green.", ("terminal",))])
        self.assertEqual(before, after)


# Every rule in lane.ACTION_RULES has at least one reply here (checked by the test), and normal talk stays fast.
CLAIMS = ("I've checked your calendar and you're free.", "I sent it to Sam.", "Done.", "Okay, done!",
          "I updated the note.", "I looked it up: it opens at nine.", "I just added it.", "I’ve already booked it.",
          "I have created the event.", "I set a reminder for five.", "I did it.", "I've read the file.",
          "That's done.", "It's all sorted.", "Everything is taken care of.", "Your reminder is set for five.",
          "The meeting has been scheduled.", "You're all set.", "It has been sent.", "Here's what I found.",
          "I see you have three meetings.", "Looks like your build failed.", "Sure, all done.")
PROMISES = ("Let me check that for you.", "Let me take a look.", "I'll look into it.", "I'm going to search for that.",
            "One moment.", "Give me a sec.", "Hang on, pulling it up.", "Checking that now.", "Looking it up now.",
            "I'm looking into it.", "Sure. Just a moment while I find it.")
FAST = ("Chicken and rice sounds great tonight.", "Well done on the workout!", "It's done when the juices run clear.",
        "Cook it until it's done in the middle.", "It takes just a minute to cook.", "Looking for something light? "
        "Try a salad.", "It's worth checking that the chicken is cooked through.", "I'm done arguing, you win.",
        "I think you should rest tonight.", "Sure, that makes sense.", "Let me think, I'd go with the bowl.",
        "Paris is the capital of France.", "I'd say about ten minutes.", "You set the bar high.")


class LaneDecision(unittest.TestCase):
    def feed_all(self, *deltas):
        decider, steps = lane.Decider(), []
        for delta in deltas:
            steps += decider.feed(delta)
        return steps + decider.feed(final=True), decider

    def test_each_action_claim_and_promise_is_a_lane_error(self):
        for text in CLAIMS:
            self.assertEqual(lane.lane_error(text), "action_claim", text)
        for text in PROMISES:
            self.assertEqual(lane.lane_error(text), "action_promise", text)
        for label, pattern in lane._RULES:
            self.assertTrue(any(pattern.search(text) for text in CLAIMS + PROMISES), pattern.pattern)

    def test_conversational_replies_stay_fast(self):
        for text in FAST:
            self.assertIsNone(lane.lane_error(text), text)
            steps, _ = self.feed_all(text)
            kinds = [s for s, _ in steps]
            self.assertEqual((kinds[0], kinds[-1], set(kinds[1:-1])), ("start", "end", {"text"}), text)
            self.assertEqual("".join(v for s, v in steps if s == "text"), text)

    def test_the_sentinel_is_held_and_hands_off_with_nothing_released(self):
        for deltas in (("<<AGENT>>",), ("<<", "AG", "ENT", ">>"), ("  \n<<AGENT>>",), ("<<AGENT",), ("<<agent>> ",)):
            steps, decider = self.feed_all(*deltas)
            self.assertEqual(steps, [("handoff", None)], deltas)
            self.assertEqual(decider.released, "")
        decider = lane.Decider()  # a whole sentinel decides at once, without waiting for the stream to end
        self.assertEqual(decider.feed("<<AG"), [])
        self.assertEqual(decider.feed("ENT>>"), [("handoff", None)])

    def test_the_first_sixteen_characters_are_held(self):
        decider = lane.Decider()
        self.assertEqual(decider.feed("Yep. "), [])
        # 16 characters now: decided, and the whole sentences in them go out
        self.assertEqual(decider.feed("Sounds good"), [("start", None), ("text", "Yep. ")])
        self.assertEqual(decider.feed(" to me. And"), [("text", "Sounds good to me. ")])
        self.assertEqual(decider.feed(final=True), [("text", "And"), ("end", None)])

    def test_a_claim_in_the_first_sentence_hands_off_before_any_text(self):
        steps, decider = self.feed_all("Sure thing, I've ", "checked your calendar. ", "You're free Friday.")
        self.assertEqual((steps, decider.released), ([("handoff", "action_claim")], ""))

    def test_a_late_claim_or_sentinel_hands_off_after_released_text(self):
        steps, decider = self.feed_all("Sure, sounds good. ", "I've added it to your calendar.")
        self.assertEqual(steps, [("start", None), ("text", "Sure, sounds good. "), ("handoff", "action_claim")])
        steps, decider = self.feed_all("Good question, honestly. ", "<<AGENT>>")
        self.assertEqual(steps[-1], ("handoff", "late_sentinel"))
        self.assertNotIn("AGENT", decider.released)

    def test_an_empty_reply_hands_off(self):
        self.assertEqual(self.feed_all()[0], [("handoff", "empty")])
        self.assertEqual(self.feed_all("  ", "\n")[0], [("handoff", "empty")])

    def test_a_run_on_first_sentence_is_released_at_a_word_break(self):
        decider = lane.Decider()
        steps = decider.feed("word " * 40)
        self.assertEqual(steps[0], ("start", None))
        self.assertTrue(steps[1][1].endswith(" "))

    def test_deterministic_agent_cases_skip_the_lean_call(self):
        from types import SimpleNamespace as NS
        spoken = {"voice_turn": True}
        self.assertEqual(lane.skip_reason(NS(voice_params={}, media=[], workspace=None)), "not_voice")
        self.assertEqual(lane.skip_reason(NS(voice_params=spoken, media=[], workspace=None), media=True), "attachments")
        self.assertEqual(lane.skip_reason(NS(voice_params=spoken, media=[{"mime": "image/jpeg"}], workspace=None)),
                         "attachments")
        self.assertEqual(lane.skip_reason(NS(voice_params=spoken, media=[], workspace={"project": "p"})), "project")
        self.assertIsNone(lane.skip_reason(NS(voice_params=spoken, media=[], workspace=None)))


class HeldGateway(Gateway):
    """The fake gateway, but the turn's final event waits for `release`: the test decides when the turn ends."""

    def __init__(self):
        super().__init__()
        self.release = threading.Event()

    async def rpc(self, client, method, **params):
        if method != "prompt.submit":
            return await super().rpc(client, method, **params)
        self.calls.append((method, params))
        *first, last = self.events
        for item in first:
            client.events.put_nowait({"method": "event", "params": item})

        async def later():
            await asyncio.to_thread(self.release.wait, 5)
            client.events.put_nowait({"method": "event", "params": last})

        asyncio.get_running_loop().create_task(later())
        return {"admission_id": "a", "status": "started", "execution_generation": 7}


def normalized_events(events):
    drop = ("seq", "timestamp", "turn_id", "session_id")
    return [{k: v for k, v in e.items() if k not in drop} for e in events]


class LaneShadow(LaneHarness):
    mode = "shadow"

    def setUp(self):
        super().setUp()
        self.shadow_path = self.bridge.STATE_DIR / lane.SHADOW_NAME

    def shadow_lines(self):
        try:
            return [json.loads(line) for line in self.shadow_path.read_text().splitlines()]
        except OSError:
            return []

    def spoken_turn(self, audio, session, *, sid="chat", text="Reply."):
        turn = self.send_turn({"voice": {"session": session.id}}, sid=sid)
        self.read_spoken(audio, turn, "reply", text)
        self.assertEqual(self.next_live(audio), (1, {"type": "turn_end", "turn_id": turn.id}))
        self.wait_for(lambda: turn.done)
        return turn

    def test_shadow_leaves_events_speech_and_gateway_params_identical(self):
        path, session = self.create()
        audio = self.audio(path)
        runs = {}
        for mode in ("off", "shadow"):
            with patch.dict(os.environ, {lane.MODE_ENV: mode}):
                before = len(self.fake.calls)
                turn = self.spoken_turn(audio, session, sid="chat-" + mode)
                self.wait_for(lambda: len(self.latency_rows()) == (1 if mode == "off" else 2))
                speech = [(m, re.sub(r"[0-9a-f]{32}", "<id>", p), b) for m, p, b in self.fake.calls[before:]
                          if "/warm" not in p]
                submit = dict(self.submits()[-1])
                for key in ("submission_id", "session_id"):
                    submit.pop(key)
                runs[mode] = (normalized_events(self.events(turn)), speech, submit)
        self.wait_for(lambda: len(self.shadow_lines()) == 1)
        self.assertEqual(runs["off"], runs["shadow"])
        self.assertEqual(len(self.model.calls), 1)  # the shadow turn's lean call, and only that one
        self.assertEqual(self.model.calls[0][1][-1], {"role": "user", "content": "What should I have for dinner?"})
        for text in ("Sure", "chicken"):
            self.assertNotIn(text, json.dumps(runs["shadow"]))

    def test_a_hanging_lean_call_never_delays_the_send(self):
        self.model.hang = True
        self.enterContext(patch.object(lane, "LEAN_TIMEOUT", 0.4))
        path, session = self.create()
        audio = self.audio(path)
        start = time.monotonic()
        turn = self.send_turn({"voice": {"session": session.id}})
        self.assertLess(time.monotonic() - start, 0.5)
        self.read_spoken(audio, turn, "reply", "Reply.")
        self.wait_for(lambda: turn.done)
        self.assertTrue(self.model.started.wait(2))
        self.wait_for(lambda: len(self.shadow_lines()) == 1)
        line = self.shadow_lines()[0]
        self.assertEqual((line["decision"], line["lane_error"], line["reply"]), ("handoff", "timeout", ""))
        self.assertTrue(self.model.cancelled.wait(2))  # the stream was closed, not left running
        self.assertFalse(lane.BACKOFF.open())
        self.assertEqual(len(self.submits()), 1)

    def test_the_row_and_the_shadow_file_carry_the_lane_fields(self):
        self.gateway = HeldGateway()
        self.enterContext(patch.object(self.turns, "_rpc", self.gateway.rpc))
        self.gateway.events = [gateway_event("tool.started", name="web_search"),
                               gateway_event("message.delta", text="Reply. "), complete()]  # spoken before the end
        path, session = self.create()
        audio = self.audio(path)
        turn = self.send_turn({"voice": {"session": session.id}})
        self.read_spoken(audio, turn, "reply", "Reply.")
        self.wait_for(lambda: turn.latency.lane_fields == ("shadow_fast", None))
        self.gateway.release.set()
        self.wait_for(lambda: turn.done)
        row = self.one_row()
        self.assertEqual(row["lane"], "shadow_fast")
        self.assertNotIn("lane_error", row)
        self.assertIsInstance(row["ms"]["lane_first_text"], int)
        self.wait_for(lambda: len(self.shadow_lines()) == 1)
        line = self.shadow_lines()[0]
        self.assertEqual({k: line[k] for k in ("words", "decision", "lane_error", "reply", "agent_tools", "agent_end",
                                                 "provider", "model")},
                         {"words": "What should I have for dinner?", "decision": "fast", "lane_error": None,
                          "reply": "Sure, chicken and rice sounds great tonight.", "agent_tools": 1,
                          "agent_end": "run.completed", "provider": "fake", "model": "fake-lane"})
        self.assertEqual(line["lean_first_text_ms"], row["ms"]["lane_first_text"])
        self.assertIsInstance(line["agent_first_text_ms"], int)
        self.assertRegex(line["t"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$")
        self.assertEqual(stat.S_IMODE(self.shadow_path.stat().st_mode), 0o600)
        raw = (self.bridge.STATE_DIR / "diagnostics" / "voice-latency.jsonl").read_text()
        self.assertNotIn("dinner", raw)  # the latency row stays content-free

    def test_sentinel_and_action_claims_are_shadow_handoffs(self):
        for n, (deltas, error) in enumerate(((["<<AG", "ENT>>"], None), (["Done, I've added it."], "action_claim"))):
            self.model.deltas = deltas
            self.gateway.events = [gateway_event("message.delta", text="Reply."), complete()]
            path, session = self.create()
            audio = self.audio(path)
            self.spoken_turn(audio, session, sid="c%d" % n)
            self.wait_for(lambda: len(self.shadow_lines()) == n + 1)
            line = self.shadow_lines()[-1]
            self.assertEqual((line["decision"], line["lane_error"]), ("handoff", error))
        self.assertEqual(self.shadow_lines()[0]["reply"], "<<AGENT>>")

    def test_one_lean_call_per_chat_and_a_failure_pauses_the_lane(self):
        path, session = self.create()
        audio = self.audio(path)
        self.assertTrue(lane.SLOTS.take(("default", "busy")))
        self.spoken_turn(audio, session, sid="busy")
        self.wait_for(lambda: len(self.shadow_lines()) == 1)
        self.assertEqual(self.shadow_lines()[0]["lane_error"], "busy")
        self.assertEqual(self.model.calls, [])
        self.model.error = RuntimeError("401 from the provider")
        self.spoken_turn(audio, session, sid="fails")
        self.wait_for(lambda: len(self.shadow_lines()) == 2)
        self.assertEqual(self.shadow_lines()[1]["lane_error"], "model_error")
        self.spoken_turn(audio, session, sid="paused")
        self.wait_for(lambda: len(self.shadow_lines()) == 3)
        self.assertEqual(self.shadow_lines()[2]["lane_error"], "unavailable")
        self.assertEqual(len(self.model.calls), 1)
        self.clock.now += lane.FAIL_BACKOFF + 1
        self.model.error = None
        self.spoken_turn(audio, session, sid="back")
        self.wait_for(lambda: len(self.shadow_lines()) == 4)
        self.assertEqual(self.shadow_lines()[3]["decision"], "fast")
        self.assertEqual(len(self.model.calls), 2)

    def test_history_learns_the_agent_exchange_never_the_shadow_reply(self):
        self.transcript = [{"role": "user", "content": "hi"}, {"role": "assistant", "content": "Hey."}]
        path, session = self.create()
        audio = self.audio(path)
        self.spoken_turn(audio, session)
        self.wait_for(lambda: len(self.shadow_lines()) == 1)
        self.wait_for(lambda: len(self.history.chats[("default", "chat")][0]) == 2)
        self.assertEqual(self.history.chats[("default", "chat")][0][-1],
                         ctx.Exchange("What should I have for dinner?", "Terminal copy, not a delta.", ()))
        self.spoken_turn(audio, session)
        self.wait_for(lambda: len(self.model.calls) == 2)
        messages = self.model.calls[1][1]
        self.assertEqual(messages[-2:], [{"role": "assistant", "content": "Terminal copy, not a delta."},
                                         {"role": "user", "content": "What should I have for dinner?"}])
        self.assertNotIn("chicken", json.dumps(messages))

    def test_a_cold_client_is_built_in_the_shadow_thread_and_marked(self):
        self.model.cold = True
        path, session = self.create()
        audio = self.audio(path)
        self.spoken_turn(audio, session)
        self.wait_for(lambda: len(self.shadow_lines()) == 1)
        line = self.shadow_lines()[0]
        self.assertEqual((line["cold"], line["decision"], self.model.warms), (True, "fast", 1))


class ShadowFile(unittest.TestCase):
    def test_the_summary_counts_lanes_wrong_lanes_and_speed(self):
        lines = [{"decision": "fast", "agent_tools": 0, "lean_first_text_ms": 600, "agent_first_text_ms": 3300},
                 {"decision": "fast", "agent_tools": 2, "lean_first_text_ms": 800, "agent_first_text_ms": 3500},
                 {"decision": "handoff", "lane_error": None, "agent_tools": 0, "lean_first_text_ms": 700},
                 {"decision": "handoff", "lane_error": "action_claim", "agent_tools": 1, "lean_first_text_ms": 650},
                 {"decision": None, "lane_error": "busy", "agent_tools": 0},
                 {"decision": "fast", "agent_tools": 0, "lean_first_text_ms": 2400, "cold": True}]
        self.assertEqual(lane.shadow_summary(lines), {
            "turns": 6, "fast": 3, "handoff": 2, "lane_errors": {"action_claim": 1, "busy": 1},
            "fast_but_agent_used_tools": 1, "sentinel_but_agent_used_no_tools": 1,
            "lean_first_text_ms": {"median": 700, "worst": 800}, "agent_first_text_ms": {"median": 3500, "worst": 3500}})
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / lane.SHADOW_NAME
            for line in lines:
                lane.append_shadow(path, {"t": "2026-12-20T18:00:00.000Z", "words": "w", "reply": "r", **line})
            import contextlib
            import io
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                self.assertEqual(lane.main(["--path", str(path), "--json"]), 0)
            self.assertEqual(json.loads(out.getvalue())["summary"]["turns"], 6)
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(lane.main(["--path", str(Path(tmp) / "missing.jsonl")]), 1)

    def test_the_shadow_file_keeps_its_newest_200_lines_and_mode_600(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / lane.SHADOW_NAME
            for n in range(205):
                lane.append_shadow(path, {"n": n, "words": "café"})
            lines = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]
            self.assertEqual((len(lines), lines[0]["n"], lines[-1]["n"], lines[0]["words"]), (200, 5, 204, "café"))
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            self.assertEqual(sorted(p.name for p in Path(tmp).iterdir()), [lane.SHADOW_NAME])


class LaneOn(LaneHarness):
    """Mode `on` with a sink that records (the next run's real sink is not built yet)."""

    mode = "on"

    def setUp(self):
        super().setUp()
        self.sink = fx.RecordingSink()
        self.enterContext(patch.object(lane, "SINK", self.sink))
        self.path, self.session = self.create()
        self.audio_stream = self.audio(self.path)

    def lane_turn(self, deltas, *, submission=None, sid="chat"):
        self.model.deltas = list(deltas)
        return self.send_turn({"voice": {"session": self.session.id},
                               **({"submission_id": submission} if submission else {})}, sid=sid)

    def finish(self, turn, *spoken):
        for i, text in enumerate(spoken):
            self.read_spoken(self.audio_stream, turn, "reply", text, index=i)
        self.assertEqual(self.next_live(self.audio_stream), (1, {"type": "turn_end", "turn_id": turn.id}))
        self.wait_for(lambda: turn.done)
        return self.events(turn)

    def assert_never(self, turn, events):
        """The contract's must-never lines for one send: one terminal event, no sentinel shown or spoken."""
        self.assertEqual(len([e for e in events if e["event"] in ("run.completed", "run.failed", "run.cancelled")]), 1)
        self.assertEqual(len([e for e in events if e["event"] == "run.started"]), 1)
        shown = json.dumps(events) + json.dumps(self.spoken_text())
        self.assertNotIn("<<", shown)
        self.assertNotIn("AGENT", shown)
        self.assertEqual({e["turn_id"] for e in events}, {turn.id})

    def test_a_fast_reply_is_spoken_through_the_normal_path_and_recorded_once(self):
        turn = self.lane_turn(fx.FAST)
        events = self.finish(turn, fx.FAST_TEXT)
        self.assert_never(turn, events)
        self.assertEqual([(e["event"], e.get("lane"), e.get("delta"), e.get("output")) for e in events],
                         [("run.started", "fast", None, None), ("message.delta", None, fx.FAST_TEXT, None),
                          ("run.completed", None, None, fx.FAST_TEXT)])
        self.assertEqual(events[-1]["runtime"], {"model": "fake-lane", "provider": "fake"})
        self.assertEqual(self.gateway.calls, [])  # no gateway connection at all, so no prompt.submit
        self.assertEqual(self.sink.calls, [(ctx.Chat("default", turn.home, "chat"), turn.submission,
                                            "What should I have for dinner?", fx.FAST_TEXT, "fake-lane")])
        row = turn.journal.get(turn.id)
        self.assertEqual((row["lane"], json.loads(row["terminal"])["event"], row["prompt"]), ("fast", "run.completed", None))
        latency = self.one_row()
        self.assertEqual((latency["lane"], latency["model"], latency["provider"], latency["end"]),
                         ("fast", "fake-lane", "fake", "finished"))
        self.assertNotIn("lane_error", latency)
        self.assertLessEqual(latency["ms"]["lane_first_text"], latency["ms"]["first_text_delta"])
        self.assertNotIn("prompt_submitted", latency["ms"])
        self.assertEqual(self.history.chats[("default", "chat")][0][-1],
                         ctx.Exchange("What should I have for dinner?", fx.FAST_TEXT, ()))

    def handed_off(self, deltas, error, *, late=None):
        turn = self.lane_turn(deltas)
        events = self.finish(turn, *([late.strip()] if late else []), "Reply.")
        self.assert_never(turn, events)
        self.assertEqual(self.submits(), [{"session_id": "chat", "submission_id": turn.submission,
                                           "text": "What should I have for dinner?", "voice_turn": True}])
        self.assertEqual([e.get("delta") for e in events if e["event"] == "message.delta"],
                         ([late] if late else []) + ["Reply."])
        self.assertEqual([e["lane"] for e in events if e["event"] == "run.started"], ["fast" if late else "agent"])
        self.assertEqual(self.sink.calls, [])
        latency = self.one_row()
        self.assertEqual((latency["lane"], latency.get("lane_error")), ("handoff", error))
        self.assertEqual(turn.journal.get(turn.id)["lane"], "handoff")
        return turn, events

    def test_the_sentinel_hands_off_in_the_same_turn_with_one_submit(self):
        turn, events = self.handed_off(fx.SENTINEL, None)
        self.assertNotIn("Sure", json.dumps(events))

    def test_an_action_claim_in_the_first_sentence_hands_off_before_anything_is_spoken(self):
        turn, events = self.handed_off(fx.EARLY_CLAIM, "action_claim")
        self.assertNotIn("calendar", json.dumps(events) + json.dumps(self.spoken_text()))

    def test_a_late_claim_hands_off_after_the_first_sentence_without_a_second_run_started(self):
        turn, events = self.handed_off(fx.LATE_CLAIM, "action_claim", late="Sure, sounds good to me. ")
        self.assertNotIn("calendar", json.dumps(events) + json.dumps(self.spoken_text()))

    def test_a_model_failure_hands_off_and_pauses_the_lane(self):
        self.model.error = RuntimeError("429 from the provider")
        self.handed_off([], "model_error")
        self.assertFalse(lane.BACKOFF.open())
        turn = self.lane_turn(fx.FAST, sid="next")
        events = self.finish(turn, "Reply.")
        self.assertEqual([e["lane"] for e in events if e["event"] == "run.started"], ["agent"])
        self.assertEqual(len(self.model.calls), 1)
        self.assertEqual(self.latency_rows()[-1].get("lane_error"), "unavailable")

    def test_stop_during_the_lean_stream_cancels_it_with_no_sink_call(self):
        self.model.hang = True
        turn = self.lane_turn([])
        self.assertTrue(self.model.started.wait(2))
        self.assertEqual(self.req("POST", f"/m/turns/{turn.id}/stop", {}), (200, {"ok": True}))
        self.wait_for(lambda: turn.done)
        self.assertTrue(self.model.cancelled.wait(2))
        events = self.events(turn)
        self.assertEqual([e["event"] for e in events], ["run.cancelled"])
        self.assertEqual((self.submits(), self.sink.calls), ([], []))
        self.assertEqual(json.loads(turn.journal.get(turn.id)["terminal"])["event"], "run.cancelled")

    def test_a_retried_send_returns_the_same_turn(self):
        self.model.gap = 0.05
        submission = uuid4().hex
        turn = self.lane_turn(fx.FAST, submission=submission)
        self.assertIs(self.lane_turn(fx.FAST, submission=submission), turn)  # while the lean reply streams
        self.finish(turn, fx.FAST_TEXT)
        self.assertIs(self.lane_turn(fx.FAST, submission=submission), turn)
        with self.turns.TURNS_LOCK:
            del self.turns.TURNS[turn.id]  # purged from memory: the journal answers
        again = self.lane_turn(fx.FAST, submission=submission)
        self.assertEqual((again.id, again.done), (turn.id, True))
        self.assertEqual([e["event"] for e in self.events(again)], ["run.completed"])
        self.assertEqual((len(self.model.calls), len(self.sink.calls), self.submits()), (1, 1, []))

    def recover(self):
        self.turns.recover_primary(self.bridge.STATE_DIR / "admissions", self.bridge.profile_home, lambda *_: None)

    def test_a_restart_never_redrives_an_inflight_fast_reply(self):
        with patch.object(lane.LaneRun, "run", lambda self: None):  # the process died right after journaling
            turn = self.lane_turn(fx.FAST)
        self.assertEqual(turn.journal.get(turn.id)["lane"], "fast")
        with self.turns.TURNS_LOCK:
            self.turns.TURNS.clear()
        self.recover()
        restored = self.turns.get_turn(turn.id)
        self.assertTrue(restored.done)
        self.assertEqual([(e["event"], e.get("error")) for e in self.events(restored)],
                         [("run.failed", lane.RESTART_ERROR)])
        self.assertEqual(self.submits(), [])
        self.assertEqual(json.loads(turn.journal.get(turn.id)["terminal"])["event"], "run.failed")

    def test_a_restart_redrives_a_handed_off_send_once_with_its_words(self):
        scheduled = []
        with patch.object(self.turns, "_schedule_drive", scheduled.append):  # the process died before the drive
            turn = self.lane_turn(fx.SENTINEL)
            self.wait_for(lambda: scheduled == [turn])
        self.assertEqual(turn.journal.get(turn.id)["lane"], "handoff")
        with self.turns.TURNS_LOCK:
            self.turns.TURNS.clear()
        self.recover()
        restored = self.turns.get_turn(turn.id)
        self.wait_for(lambda: restored.done)
        self.assertEqual(self.submits(), [{"session_id": "chat", "submission_id": turn.submission,
                                           "text": "What should I have for dinner?"}])
        self.assertEqual(json.loads(turn.journal.get(turn.id)["terminal"])["event"], "run.completed")

    def test_typed_sends_and_deterministic_agent_cases_make_no_lean_call(self):
        typed = self.send_turn(sid="typed")
        self.wait_for(lambda: typed.done)
        self.assertNotIn("lane", next(e for e in self.events(typed) if e["event"] == "run.started"))
        from types import SimpleNamespace as NS
        driven = []
        fake = NS(voice_params={"voice_turn": True}, media=[], workspace={"project": "p"}, latency=None, journal=None,
                  profile="default", home=self.bridge.HERMES, sid="proj", text="x")
        lane.begin(fake, drive=lambda: driven.append(1))
        self.assertEqual((driven, fake.lane_label), ([1], "agent"))
        fake = NS(voice_params={"voice_turn": True}, media=[], workspace=None, latency=None, journal=None,
                  profile="default", home=self.bridge.HERMES, sid="media", text="x")
        lane.begin(fake, media=True, drive=lambda: driven.append(2))
        self.assertEqual(driven, [1, 2])
        self.assertEqual(self.model.calls, [])

    def test_a_slow_lean_model_hands_off_at_the_decision_timeout(self):
        self.model.hang = True
        self.enterContext(patch.object(lane, "DECISION_TIMEOUT", 0.3))
        self.handed_off([], "timeout")
        self.assertTrue(self.model.cancelled.wait(2))
        self.assertFalse(lane.BACKOFF.open())

    def test_a_late_sentinel_hands_off_and_is_never_shown(self):
        self.handed_off(["Good question, honestly. ", "<<AGENT>>"], "late_sentinel", late="Good question, honestly. ")

    def test_stop_after_text_went_out_keeps_what_was_said_and_records_nothing(self):
        self.model.gap = 0.3
        turn = self.lane_turn(["Okay so first, ", "rest a bit. ", "Then eat. ", "Then sleep."])
        self.read_spoken(self.audio_stream, turn, "reply", "Okay so first, rest a bit.")
        self.assertEqual(self.req("POST", f"/m/turns/{turn.id}/stop", {}), (200, {"ok": True}))
        self.wait_for(lambda: turn.done)
        events = self.events(turn)
        self.assertEqual([e["event"] for e in events], ["run.started", "message.delta", "run.cancelled"])
        self.assertEqual(events[-1]["output"], "Okay so first, rest a bit. ")
        self.assertEqual((self.submits(), self.sink.calls), ([], []))
        self.assertEqual(self.req("POST", f"/m/turns/{turn.id}/stop", {})[0], 200)  # a second stop is harmless

    def test_the_real_model_failing_to_build_its_client_turns_the_lane_off(self):
        real = lane.HermesLaneModel("anthropic", "claude-sonnet-5-5")
        resets = []
        with patch.object(lane, "MODEL_FACTORY", lambda provider, model: real), \
                patch.object(lane.HermesLaneModel, "client", side_effect=ImportError("no agent.auxiliary_client")), \
                patch.object(lane.HermesLaneModel, "reset", lambda self: resets.append(1)):
            turn = self.lane_turn(fx.FAST)  # not built yet: this turn runs as agent and the build starts beside it
            self.finish(turn, "Reply.")
            self.assertEqual(self.latency_rows()[-1].get("lane_error"), "cold")
            self.wait_for(lambda: resets == [1])
        self.assertFalse(lane.BACKOFF.open())
        turn = self.lane_turn(fx.FAST, sid="next")
        self.finish(turn, "Reply.")
        self.assertEqual(self.latency_rows()[-1].get("lane_error"), "unavailable")
        self.assertEqual((len(self.submits()), self.model.calls), (2, []))

    def test_a_cold_client_runs_the_turn_as_agent_and_warms_for_the_next(self):
        self.model.cold = True
        turn = self.lane_turn(fx.FAST)
        events = self.finish(turn, "Reply.")
        self.assertEqual([e["lane"] for e in events if e["event"] == "run.started"], ["agent"])
        self.assertEqual(self.latency_rows()[-1].get("lane_error"), "cold")
        self.wait_for(lambda: self.model.warms == 1 and not self.model.cold)
        self.assertTrue(lane.BACKOFF.open())  # cold is not a failure
        turn = self.lane_turn(fx.FAST, sid="warm")
        events = self.finish(turn, fx.FAST_TEXT)
        self.assertEqual([e.get("lane") for e in events if e["event"] == "run.started"], ["fast"])
        self.assertEqual(len(self.submits()), 1)

    def test_prewarm_builds_the_client_once_and_only_when_the_lane_is_on(self):
        self.model.cold = True
        with patch.dict(os.environ, {lane.MODE_ENV: "off"}):
            self.assertIsNone(lane.prewarm())
        self.assertEqual(self.model.warms, 0)
        thread = lane.prewarm()
        thread.join(2)
        self.assertEqual((self.model.warms, self.model.ready(), lane.prewarm()), (1, True, None))
        broken = lane.FakeLaneModel(cold=True, warm_error=OSError("no credentials"))
        with patch.object(lane, "lane_model", lambda cfg: broken):
            lane.prewarm().join(2)
        self.assertFalse(lane.BACKOFF.open())

    def test_must_never_two_replies_a_shown_sentinel_or_lost_words(self):
        cases = {"fast": (fx.FAST, False), "sentinel": (fx.SENTINEL, True), "claim": (fx.EARLY_CLAIM, True),
                 "late": (fx.LATE_CLAIM, True), "promise": (["Let me check that for you."], True),
                 "empty": ([" "], True)}
        for sid, (deltas, handoff) in cases.items():
            words = "words for " + sid
            self.model.deltas = list(deltas)
            turn = self.send_turn({"text": words, "voice": {"session": self.session.id}}, sid=sid)
            self.wait_for(lambda: turn.done)
            events = self.events(turn)
            self.assertEqual(len([e for e in events if e["event"].startswith("run.") and e["event"] != "run.started"]),
                             1, sid)
            submits = [p for p in self.submits() if p["session_id"] == sid]
            self.assertEqual(submits, [{"session_id": sid, "submission_id": turn.submission, "text": words,
                                        "voice_turn": True}] if handoff else [], sid)
            shown = json.dumps(events)
            self.assertNotIn("AGENT", shown, sid)
            self.assertNotIn("<<", shown, sid)
        self.assertNotIn("AGENT", json.dumps(self.spoken_text()))
        self.assertEqual([call[2] for call in self.sink.calls], ["words for fast"])


class LaneOnDefaultSink(LaneHarness):
    mode = "on"

    def test_on_with_the_default_sink_behaves_as_shadow(self):
        path, session = self.create()
        audio = self.audio(path)
        turn = self.voice_turn(session)
        self.read_spoken(audio, turn, "reply", "Reply.")
        self.wait_for(lambda: turn.done)
        started = [e for e in self.events(turn) if e["event"] == "run.started"]
        self.assertEqual(len(started), 1)
        self.assertNotIn("lane", started[0])
        self.assertEqual(len(self.submits()), 1)
        self.wait_for(lambda: len(self.model.calls) == 1)
        self.wait_for(lambda: (self.bridge.STATE_DIR / lane.SHADOW_NAME).exists())
        self.assertIn(self.one_row().get("lane"), ("shadow_fast", None))  # None only if the row beat the lean call
