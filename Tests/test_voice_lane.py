"""Fast voice lane (contract v1.4) on the real bridge handler, with the fake gateway, fake speech and a fake model."""
import _isolation  # noqa: F401
import json
import os
import time
from unittest.mock import AsyncMock, patch
from uuid import uuid4

from test_voice_http import VoiceHTTPHarness, voice
from test_voice_turns import Gateway, complete, gateway_event

import bridge_lane as lane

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
        self.enterContext(patch.object(lane, "BACKOFF", lane.Backoff()))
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
