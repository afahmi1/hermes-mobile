#!/usr/bin/env python3
"""Planner gate: the bridge's voice path against the REAL speech service, on test ports only.

Run from a worktree that has the bridge half, under the bridge's Python, with
HERMES_MOBILE_STATE_DIR and TMPDIR set to scratch dirs and VOICE_PROBE_OUT set to an output dir:
    python Tools/voice/verify_bridge_real.py
It starts PrometheusVoice on a free port, drives voice turns through the real bridge handler with
a fake gateway, and checks what reaches the phone's audio stream. Never touches 9131 or 9145.

VOICE_PROBE_PORT=<port> uses the service already running there, as it is: nothing is started, warmed or stopped, and
PVOICE_DATA must name its data folder. Right after that service's start the first reply meets a cold model.
"""
import os, sys
sys.path[:0] = [os.path.join(os.getcwd(), "Tests"), os.path.join(os.getcwd(), "Bridge")]
import _isolation  # noqa: E402,F401
import json, socket, subprocess, tempfile, time, unittest, urllib.request, wave  # noqa: E402
from pathlib import Path  # noqa: E402
from unittest.mock import patch  # noqa: E402
from uuid import uuid4  # noqa: E402

from test_voice_turns import VoiceTurns, gateway_event, complete, voice  # noqa: E402

PV = Path(os.environ.get("PVOICE_REPO", "/Users/afahmi/PrometheusVoice"))
OUT = Path(os.environ["VOICE_PROBE_OUT"])
OUT.mkdir(parents=True, exist_ok=True)
PORT = int(os.environ.get("VOICE_PROBE_PORT", "0"))
if PORT in (9131, 9145):
    sys.exit("That is the live bridge or speech service.")


class RealSpeech(VoiceTurns):
    @classmethod
    def setUpClass(cls):
        cls.proc = None
        if PORT:
            cls.data, cls.url = os.environ["PVOICE_DATA"], f"http://127.0.0.1:{PORT}"
            return cls.loaded()
        s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close()
        cls.data = tempfile.mkdtemp(prefix="pv-real-")
        cls.proc = subprocess.Popen([str(PV / ".venv/bin/python"), "-m", "pvoice.server"], cwd=PV,
                                    env=dict(os.environ, PVOICE_PORT=str(port), PVOICE_DATA=cls.data),
                                    stdout=open(cls.data + "/server.log", "w"), stderr=subprocess.STDOUT)
        cls.url = f"http://127.0.0.1:{port}"
        cls.loaded()
        body = json.dumps({"text": "Warm up."}).encode()
        urllib.request.urlopen(urllib.request.Request(cls.url + "/v1/speak", data=body,
                               headers={"Content-Type": "application/json"}), timeout=60).read()

    @classmethod
    def loaded(cls):
        for _ in range(1200):
            try:
                if json.load(urllib.request.urlopen(cls.url + "/health", timeout=2)).get("model_loaded"):
                    return
            except Exception:
                pass
            time.sleep(0.1)
        raise RuntimeError("speech service did not load")

    @classmethod
    def tearDownClass(cls):
        if cls.proc is None:
            return
        cls.proc.terminate()
        try:
            cls.proc.wait(10)
        except Exception:
            cls.proc.kill()

    def setUp(self):
        super().setUp()
        self.enterContext(patch.dict(os.environ, PVOICE_URL=self.url))
        self.enterContext(patch.object(voice, "HEALTH", voice.Health(self.clock)))
        self.sessions = voice.Sessions(self.clock)
        self.enterContext(patch.object(voice, "SESSIONS", self.sessions))
        self.enterContext(patch.object(voice, "KEEPALIVE_SECONDS", 0.2))

    def collect(self, audio, until, limit=90.0):
        """Read frames until until(event) is true. Returns (events, pcm_bytes, first_pcm_at)."""
        events, pcm, first = [], bytearray(), None
        deadline = time.monotonic() + limit
        while time.monotonic() < deadline:
            frame = self.next_frame(audio)
            if frame is None:
                break
            kind, payload = frame
            if kind == 2:
                if first is None:
                    first = time.monotonic()
                pcm += payload
            elif kind == 1 and payload.get("type") != "keepalive":
                events.append(payload)
                if until(payload):
                    return events, bytes(pcm), first
        self.fail(f"stream ended or timed out before the expected event; events={events}")

    def save(self, name, pcm):
        with wave.open(str(OUT / name), "wb") as w:
            w.setnchannels(1); w.setsampwidth(2); w.setframerate(24000); w.writeframes(pcm)

    def test_1_capability_and_spoken_turn(self):
        self.assertTrue(self.has_voice(), "voice_v1 must be advertised with the real service up")
        self.gateway.events = [
            gateway_event("tool.started", name="terminal"),
            gateway_event("reasoning.delta", text="Hidden reasoning that must never be spoken."),
            gateway_event("message.delta", text="The build finished in 42 seconds. "),
            gateway_event("message.delta", text="All 318 tests passed, "),
            gateway_event("message.delta", text="and I pushed it to the branch."),
            complete()]
        path, session = self.create()
        audio = self.audio(path)
        t0 = time.monotonic()
        turn = self.send_turn({"voice": {"session": session.id}, "submission_id": uuid4().hex})
        events, pcm, first = self.collect(audio, lambda e: e.get("type") == "turn_end")
        starts = [e for e in events if e.get("type") == "sentence_start"]
        self.assertTrue(pcm, f"the reply was not spoken: turn_end {time.monotonic() - t0:.2f} s after the send, no audio")
        seconds = len(pcm) / 2 / 24000
        self.save("turn.wav", pcm)
        print(f"\nPROBE turn: first_audio_ms={(first - t0) * 1000:.0f} audio_s={seconds:.2f} "
              f"pieces={[(e['kind'], e['spoken']) for e in starts]}")
        spoken = " ".join(e["spoken"] for e in starts if e["kind"] == "reply").lower()
        self.assertIn("forty", spoken); self.assertIn("three hundred", spoken)
        self.assertNotIn("hidden", " ".join(e["spoken"] for e in starts).lower())
        self.assertTrue(all("raw" not in e and e.get("turn_id") == turn.id for e in starts))
        self.assertEqual(len(pcm) % 2, 0)
        self.assertTrue(4.0 <= seconds <= 40.0, seconds)
        self.assertLess(first - t0, 10.0 if PORT else 3.0)
        self.assertEqual(events[-1], {"type": "turn_end", "turn_id": turn.id})
        self.wait_for(lambda: turn.done)
        deltas = [e for e in self.events(turn) if e.get("event") == "message.delta"]
        self.assertEqual(len(deltas), 3, "the text turn must be unchanged by voice")
        self.assertTrue(self.submits()[-1].get("voice_turn"))
        self.wait_for(self.latency_rows)
        print("PROBE row:", json.dumps(self.latency_rows()[-1]))

    def test_2_barge_then_interrupted_turn(self):
        long = ("I looked at three ways to do this. The first one reuses what the app already has, "
                "which is the least work. The second adds a new server, and I do not think it is worth it. ")
        self.gateway.events = [gateway_event("message.delta", text=long), complete()]
        path, session = self.create()
        audio = self.audio(path)
        turn = self.send_turn({"voice": {"session": session.id}, "submission_id": uuid4().hex})
        # wait for the first audio, then talk over it
        while (frame := self.next_frame(audio)) and frame[0] != 2:
            self.assertNotEqual(frame[1].get("type"), "turn_end", "the reply was not spoken")
        self.assertIsNotNone(frame)
        t0 = time.monotonic()
        status, body = self.req("POST", path + "/barge", {"heard_ms": 300})
        self.assertEqual((status, body.get("ok")), (200, True))
        events, pcm, _ = self.collect(audio, lambda e: e.get("type") == "flushed", limit=5)
        flushed_ms = (time.monotonic() - t0) * 1000
        print(f"\nPROBE barge: flushed_after_ms={flushed_ms:.0f} pcm_before_flush_s={len(pcm) / 48000:.2f}")
        self.assertLess(flushed_ms, 1500)
        self.wait_for(lambda: turn.done)
        # the next voice turn is marked interrupted and is spoken
        self.gateway.events = [gateway_event("message.delta", text="Okay, stopping there."), complete()]
        turn2 = self.send_turn({"voice": {"session": session.id}, "submission_id": uuid4().hex}, sid="chat2")
        events, pcm, _ = self.collect(audio, lambda e: e.get("type") == "turn_end" and e.get("turn_id") == turn2.id)
        self.save("after-barge.wav", pcm)
        mine = [e for e in events if e.get("type") == "sentence_start"]
        self.assertTrue(mine and all(e["turn_id"] == turn2.id for e in mine), events)
        self.assertGreater(len(pcm) / 48000, 0.5)
        self.assertTrue(self.submits()[-1].get("interrupted"), self.submits()[-1])
        feedback = Path(self.data, "feedback.jsonl")
        self.assertTrue(feedback.exists() and "interrupted" in feedback.read_text())


if __name__ == "__main__":
    unittest.main(verbosity=2, defaultTest=["RealSpeech.test_1_capability_and_spoken_turn",
                                           "RealSpeech.test_2_barge_then_interrupted_turn"])
