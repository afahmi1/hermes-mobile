"""Live Activity pushes from the bridge: registration (direct APNs key only), turn events mapped to the phone's
content state, coalescing of routine steps, the outcome ending the activity, APNs headers, and dead tokens.
No network: the sender is replaced. The content state shape is pinned by a fixture the Swift suite also decodes."""
import json
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "Bridge"), str(ROOT / "Tests")]

import bridge_live_activity as la
import bridge_push

TOKEN = "ab" * 32
FIXTURE = ROOT / "Tests" / "fixtures" / "live-activity-content-state.json"


class FakeTimer:
    made = []

    def __init__(self, wait, fn, args=()):
        self.wait, self.fn, self.args, self.cancelled, self.daemon = wait, fn, args, False, False
        FakeTimer.made.append(self)

    def start(self):
        pass

    def cancel(self):
        self.cancelled = True

    def fire(self):
        if not self.cancelled:
            self.fn(*self.args)


class Harness(unittest.TestCase):
    def setUp(self):
        FakeTimer.made = []
        self.now = 1_800_000_000.0
        self.sent = []
        self.answer = (200, "")
        self.config = bridge_push.Config("/tmp/key.p8", "KEYID", "TEAM", "wtf.zayd.hermesmobile")
        self.pusher = SimpleNamespace(
            config=lambda: self.config, clock=lambda: self.now, log=lambda message: None,
            _bearer=lambda config: "jwt", _title=lambda profile, session: "Plate B\nsecond line",
            send=self.fake_send)
        self.live = la.LiveActivities(self.pusher, timer=FakeTimer)
        self.turn = SimpleNamespace(profile="default", sid="20261214_1", canonical_sid="20261214_1",
                                    id="turn_abc", started=self.now - 30)

    def fake_send(self, url, headers, body):
        self.sent.append((url, headers, json.loads(body)))
        return self.answer

    def register(self, session="20261214_1", device="dev1", activity="A1"):
        return self.live.register(device, TOKEN, "sandbox", "wtf.zayd.hermesmobile", activity, "default", session)

    def states(self):
        return [body["aps"]["content-state"] for _, _, body in self.sent]


class Registration(Harness):
    def test_direct_key_only(self):
        self.assertTrue(self.register())
        self.config = bridge_push.relay.RelayConfig("https://push.example")
        self.assertFalse(self.register(activity="A2"), "the relay path never takes Live Activity tokens")
        self.config = None
        self.assertFalse(self.register(activity="A3"))
        self.assertEqual({("dev1", "A1")}, set(self.live.entries))

    def test_validation(self):
        good = {"token": TOKEN, "environment": "production", "topic": "wtf.zayd.hermesmobile",
                "activity": "6A2F0C1E-0000-4000-8000-000000000001", "profile": "default", "session": "20261214_1"}
        self.assertEqual((TOKEN, "production", "wtf.zayd.hermesmobile", good["activity"], "default", "20261214_1"),
                         la.valid_registration(good))
        self.assertIsNotNone(la.valid_registration({**good, "session": None, "topic": None}))
        for bad in ({"token": "zz"}, {"environment": "staging"}, {"activity": "a/b"}, {"profile": "Bad Name"},
                    {"session": "a b"}, {"topic": "-x"}, {"activity": 3}):
            self.assertIsNone(la.valid_registration({**good, **bad}), bad)
        self.assertIsNone(la.valid_registration(None))

    def test_new_activity_for_the_same_chat_replaces_the_old(self):
        self.register(activity="A1")
        self.register(activity="A2")
        self.assertEqual({("dev1", "A2")}, set(self.live.entries))

    def test_forget_device_and_expiry(self):
        self.register()
        self.register(device="dev2", activity="B1")
        self.live.forget_device("dev1")
        self.assertEqual({("dev2", "B1")}, set(self.live.entries))
        self.now += la.ACTIVITY_TTL + 1
        self.live.on_event(self.turn, "tool.started", {"tool_name": "terminal"})
        self.assertEqual({}, self.live.entries)
        self.assertEqual([], self.sent)


class Events(Harness):
    def test_steps_approval_and_outcome(self):
        self.register()
        self.live.on_event(self.turn, "tool.started", {"tool_name": "terminal", "preview": "  git status\nmore"})
        url, headers, body = self.sent[-1]
        self.assertEqual("https://api.sandbox.push.apple.com/3/device/" + TOKEN, url)
        self.assertEqual("liveactivity", headers["apns-push-type"])
        self.assertEqual("wtf.zayd.hermesmobile.push-type.liveactivity", headers["apns-topic"])
        self.assertEqual("10", headers["apns-priority"], "the first state is a phase change")
        self.assertEqual("update", body["aps"]["event"])
        self.assertEqual(int(self.now), body["aps"]["timestamp"])
        self.assertEqual(int(self.now + la.STALE_AFTER), body["aps"]["stale-date"])
        state = body["aps"]["content-state"]
        self.assertEqual({"phase": "working", "title": "Plate B", "session": "20261214_1",
                          "step": {"kind": "tool", "title": "Terminal", "detail": "git status"},
                          "startedAt": la.apple_time(self.now - 30)}, state)

        # A second step inside MIN_INTERVAL is coalesced, then flushed with the latest one.
        self.now += 1
        self.live.on_event(self.turn, "tool.completed", {"tool_name": "terminal"})
        self.live.on_event(self.turn, "tool.started", {"tool_name": "web_search", "preview": "battery chemistry"})
        self.assertEqual(1, len(self.sent))
        self.assertEqual(1, len(FakeTimer.made), "one flush timer, not one per event")
        self.now += la.MIN_INTERVAL
        FakeTimer.made[0].fire()
        self.assertEqual(2, len(self.sent))
        self.assertEqual("5", self.sent[-1][1]["apns-priority"], "routine steps are low priority")
        self.assertEqual({"kind": "tool", "title": "Web search", "detail": "battery chemistry"}, self.states()[-1]["step"])

        # An approval goes at once, with the ids the Lock Screen buttons answer with and an alert.
        self.now += 1
        self.live.on_event(self.turn, "approval.request", {"request_id": "req-1", "execution_generation": 4,
                                                           "description": "Push four commits.", "command": "git push",
                                                           "choices": ["once", "session", "deny"]})
        url, headers, body = self.sent[-1]
        self.assertEqual("10", headers["apns-priority"])
        self.assertEqual({"requestId": "req-1", "runId": "turn_abc", "generation": 4, "summary": "Push four commits.",
                          "canApproveOnce": True}, body["aps"]["content-state"]["approval"])
        self.assertEqual({"title": "Plate B", "body": "Needs your approval"}, body["aps"]["alert"])
        self.assertEqual(100, body["aps"]["relevance-score"])

        # A status line doesn't hide a waiting approval; its resolution does.
        self.live.on_event(self.turn, "status", {"text": "pondering"})
        self.assertEqual(3, len(self.sent))
        self.live.on_event(self.turn, "approval.resolved", {"request_id": "req-1"})
        self.assertEqual(("working", "Working"), (self.states()[-1]["phase"], self.states()[-1]["step"]["title"]))
        self.assertNotIn("approval", self.states()[-1])

        # The outcome ends the activity and forgets the token.
        self.now += 60
        self.live.on_event(self.turn, "run.completed", {"output": "done"})
        url, headers, body = self.sent[-1]
        self.assertEqual("end", body["aps"]["event"])
        self.assertEqual(int(self.now + 4 * 3600), body["aps"]["dismissal-date"])
        self.assertEqual(("done", "Reply ready"), (body["aps"]["content-state"]["phase"],
                                                   body["aps"]["content-state"]["step"]["title"]))
        self.assertEqual(la.apple_time(self.now), body["aps"]["content-state"]["endedAt"])
        self.assertEqual({}, self.live.entries)
        self.live.on_event(self.turn, "status", {"text": "late"})
        self.assertEqual(5, len(self.sent), "nothing after the end")

    def test_failure_question_and_cancel(self):
        self.register()
        self.live.on_event(self.turn, "clarify.request", {"request_id": "q1", "question": "Which branch?"})
        self.assertEqual(("question", "Hermes has a question"), (self.states()[-1]["phase"], self.states()[-1]["step"]["title"]))
        self.assertNotIn("Which branch", json.dumps(self.sent[-1][2]), "the question itself stays off the Lock Screen")
        self.live.on_event(self.turn, "run.failed", {"error": "Provider returned 529: overloaded\nTraceback"})
        self.assertEqual({"kind": "error", "title": "Failed", "detail": "Provider returned 529: overloaded"},
                         self.states()[-1]["step"])
        self.register(activity="A2")
        self.live.on_event(self.turn, "run.cancelled", {})
        self.assertEqual("stopped", self.states()[-1]["phase"])

    def test_only_this_chat_and_profile(self):
        self.register(session="other")
        self.live.on_event(self.turn, "tool.started", {"tool_name": "terminal"})
        self.assertEqual([], self.sent)
        self.turn.canonical_sid = "other"  # a compressed session continues under a new id
        self.live.on_event(self.turn, "tool.started", {"tool_name": "terminal"})
        self.assertEqual(1, len(self.sent))
        other_bot = SimpleNamespace(**{**vars(self.turn), "profile": "research"})
        self.live.on_event(other_bot, "run.completed", {})
        self.assertEqual(1, len(self.sent))

    def test_dead_token_and_relay_switch(self):
        self.register()
        self.answer = (410, "Unregistered")
        self.live.on_event(self.turn, "tool.started", {"tool_name": "terminal"})
        self.assertEqual({}, self.live.entries, "a dead token goes")
        self.answer = (200, "")
        self.register()
        self.config = bridge_push.relay.RelayConfig("https://push.example")
        self.live.on_event(self.turn, "run.completed", {})
        self.assertEqual(1, len(self.sent), "nothing goes once the bridge is on the relay")

    def test_transport_error_never_raises(self):
        self.register()

        def boom(*args):
            raise OSError("down")
        self.pusher.send = boom
        self.live.on_event(self.turn, "tool.started", {"tool_name": "terminal"})


class Shape(Harness):
    def test_content_state_matches_the_swift_fixture(self):
        """The Swift suite decodes this same file as AgentActivityAttributes.ContentState."""
        self.register()
        self.now = 1_800_000_000.0
        self.turn.started = self.now - 95
        self.live.on_event(self.turn, "approval.request", {"request_id": "req-1", "execution_generation": 3,
                                                           "description": "Push four commits.", "command": "git push",
                                                           "choices": ["once", "deny"]})
        self.assertEqual(json.loads(FIXTURE.read_text()), self.states()[-1])
        self.assertEqual(1_800_000_000 - 95 - la.APPLE_EPOCH, self.states()[-1]["startedAt"], "seconds since 2001")

    def test_helpers(self):
        self.assertEqual("Web search", la.tool_title("web_search"))
        self.assertEqual("Browser navigate", la.tool_title("browser.navigate"))
        self.assertEqual("Tool", la.tool_title(""))
        self.assertEqual("abc", la.one_line("\n  abc  \n def", 10))
        self.assertEqual("abcdefghi…", la.one_line("abcdefghijkl", 10))
        self.assertIsNone(la.one_line("  \n ", 10))
        self.assertEqual(0.0, la.apple_time(la.APPLE_EPOCH))


if __name__ == "__main__":
    unittest.main()
