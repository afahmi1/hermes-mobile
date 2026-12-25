"""A cold or busy speech model must not cost him the spoken reply. The stand-in is slow the way the service is."""
import _isolation  # noqa: F401
import os
import socket
import threading
import time
import unittest
from contextlib import redirect_stderr
from io import StringIO
from unittest.mock import patch

from test_voice_fake_service import PCM
from test_voice_http import voice
from test_voice_turns import VoiceTurnHarness, complete, gateway_event

COLD = 3.2  # seconds of model work before the first audio; his Mac's was cut at 2996 ms and had not finished
REPLY = ["I can hear you.", "What is next?"]


def closed_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return "http://127.0.0.1:%s" % s.getsockname()[1]


class ColdHarness(VoiceTurnHarness):
    def setUp(self):
        super().setUp()
        self.say("I can hear you. ", "What is next?")

    def say(self, *deltas):
        """What the model answers, in the pieces it arrives in."""
        self.gateway.events = [*(gateway_event("message.delta", text=text) for text in deltas), complete()]

    def turn(self, session, sid="chat"):
        return self.send_turn({"voice": {"session": session.id}}, sid=sid)

    def heard(self, audio, turn, limit=15.0):
        """(the sentences the phone was told of, how much audio came, seconds to the first) up to this turn's end."""
        said, pcm, first, begin = [], 0, None, time.monotonic()
        while time.monotonic() - begin < limit:
            kind, data = self.next_frame(audio)
            if kind == 2:
                self.assertEqual(PCM, data)
                first, pcm = first or time.monotonic() - begin, pcm + 1
            elif data["type"] == "sentence_start":
                said.append(data["spoken"])
            elif data == {"type": "turn_end", "turn_id": turn.id}:
                return said, pcm, first
            else:
                self.assertEqual("keepalive", data["type"])
        self.fail("No turn_end in %s s" % limit)

    def texts(self):
        """Everything the bridge asked the speech service to say, in order."""
        return "".join(body.get("delta", "") for _, path, body in self.fake.calls if path.endswith("/text"))

    def ready_in(self, seconds):
        """The model gives its first audio that long from now, however busy this Mac is."""
        self.fake.cold_s = 60.0
        timer = threading.Timer(seconds, setattr, (self.fake, "cold_s", 0.0))
        timer.start()
        self.addCleanup(timer.cancel)

    def warmed(self):
        """The label of the warm call that is out, once it is back."""
        with self.sessions.warm.lock:
            call = self.sessions.warm.current
        self.wait_for(lambda: self.sessions.warm.current is None)
        return call and call.label


class ColdModel(ColdHarness):
    def test_a_reply_is_spoken_through_a_cold_start(self):
        """His turn of 2026-12-25 08:38: the model has seconds of work left when the reply is ready."""
        self.fake.cold_s = 60.0
        path, session = self.create()
        audio = self.audio(path)
        turn = self.turn(session)
        self.wait_for(lambda: turn.done)  # the text never waits for the voice
        self.wait_for(lambda: self.texts() == " ".join(REPLY))  # nor does the service wait to take it
        self.ready_in(COLD)
        said, pcm, first = self.heard(audio, turn)
        self.assertEqual((REPLY, 2), (said, pcm))
        self.assertGreater(first, COLD - 0.2)
        self.assertEqual(" ".join(REPLY), self.texts())
        self.assertEqual(1, len(self.fake.sessions))
        row = self.one_row()
        self.assertEqual("written", row["phone_pcm"])
        self.assertNotIn("speech_error", row)

    def test_a_slow_warm_does_not_leave_the_next_conversation_cold(self):
        """The 11 seconds before it: he opened voice, closed it, and opened it again."""
        self.fake.cold_s = COLD
        first, _ = self.create()
        self.wait_for(lambda: self.fake.warm_count() == 1)
        self.assertEqual(200, self.req("DELETE", first)[0])
        time.sleep(COLD)
        self.assertIn(self.warmed(), ("warmed", None))  # None: it was back already
        self.assertEqual(0, self.fake.cold_s)  # the bridge let it finish
        path, session = self.create()
        self.wait_for(lambda: self.fake.warm_count() == 2)
        audio = self.audio(path)
        self.assertEqual((REPLY, 2), self.heard(audio, self.turn(session))[:2])

    def test_a_busy_service_may_be_late_with_every_answer(self):
        gates = {action: self.fake.stall(action) for action in ("sessions", "audio", "text")}
        path, session = self.create()
        audio = self.audio(path)
        turn = self.turn(session)
        for action, (entered, release) in gates.items():  # in the order they are made
            self.assertTrue(entered.wait(3), action)
            time.sleep(2.3)  # each of these calls had 2 s
            release.set()
        self.assertEqual((REPLY, 2), self.heard(audio, turn)[:2])
        self.assertEqual(" ".join(REPLY), self.texts())
        self.assertEqual(1, len(self.fake.sessions))

    def test_a_long_reply_can_wait_for_the_service(self):
        """The model has written all of it before the service takes the first word."""
        entered, release = self.fake.stall("sessions")
        self.say(*("w%d " % n for n in range(700)))
        path, session = self.create()
        audio = self.audio(path)
        turn = self.turn(session)
        self.assertTrue(entered.wait(3))
        self.wait_for(lambda: turn.done)
        release.set()
        said, pcm, _ = self.heard(audio, turn)
        self.assertGreater(pcm, 0)
        self.assertIn("w59", " ".join(said))

    def test_the_wait_ends_and_counts_from_the_sentence(self):
        self.assertEqual(10.0, voice.SPEECH_WAIT)
        self.enterContext(patch.object(voice, "SPEECH_WAIT", 2.0))
        self.fake.cold_s = 60.0
        entered, release = self.fake.stall("sessions")
        path, session = self.create()
        audio = self.audio(path)
        turn = self.turn(session)
        self.assertTrue(entered.wait(3))  # the sentence is ready
        begin = time.monotonic()
        time.sleep(1.2)
        release.set()  # what the service took to answer is part of the wait
        self.assertEqual(([], 0, None), self.heard(audio, turn))
        self.assertTrue(1.8 < time.monotonic() - begin < 3.0, time.monotonic() - begin)
        self.assertEqual("timeout", self.one_row()["speech_error"])
        self.assertEqual(list(self.fake.sessions), self.fake.deleted)  # nothing of it is made later

    def test_the_wait_behind_another_line_is_not_the_replys(self):
        self.enterContext(patch.object(voice, "SPEECH_WAIT", 2.0))
        path, session = self.create()
        self.warmed()
        audio = self.audio(path)
        self.ready_in(1.2)
        self.assertEqual(200, self.req("POST", path + "/say", {"text": "One line.", "kind": "status"})[0])
        turn = self.turn(session)
        while self.next_frame(audio)[0] != 2:
            pass
        self.ready_in(1.2)
        self.assertEqual((REPLY, 2), self.heard(audio, turn)[:2])


class Warming(ColdHarness):
    def test_a_warm_that_timed_out_does_not_hold_back_the_next(self):
        self.enterContext(patch.object(voice, "WARM_TIMEOUT", 0.3))
        self.fake.cold_s = 0.8
        self.create()
        self.assertEqual("timeout", self.warmed())
        path, session = self.create()
        self.wait_for(lambda: self.fake.warm_count() == 2)
        self.warmed()
        audio = self.audio(path)
        self.assertEqual((REPLY, 2), self.heard(audio, self.turn(session))[:2])
        self.wait_for(lambda: self.fake.warm_count() == 3)
        self.assertIn(self.one_row()["speech_warm"], ("timeout", "pending", "skipped"))

    def test_a_warm_that_was_refused_does_not_hold_back_the_next(self):
        with patch.dict(os.environ, PVOICE_URL=closed_port()):
            voice.warm_up()
            self.warmed()
        self.assertEqual(0, self.fake.warm_count())
        self.create()
        self.wait_for(lambda: self.fake.warm_count() == 1)

    def test_warm_up_shares_the_call_that_is_out_and_never_raises(self):
        self.fake.cold_s = 0.5
        voice.warm_up()
        self.create()
        voice.warm_up()
        self.assertEqual("warmed", self.warmed())
        self.assertEqual(1, self.fake.warm_count())
        with patch.dict(os.environ, PVOICE_URL="not-an-http-url"):
            voice.warm_up()


class Unspoken(ColdHarness):
    """Each word of bridge_latency.SPEECH_ERRORS: in the turn's row and in one line of the bridge's log."""

    def lines(self, log):
        return [line for line in log.getvalue().splitlines() if " voice: " in line]

    def silent(self, word, *, read=True, during=None, prepare=lambda session: None, sentences=0):
        path, session = self.create()
        self.warmed()
        prepare(session)
        audio = self.audio(path) if read else None
        with redirect_stderr(StringIO()) as log:
            turn = self.turn(session)
            if during:
                during(path)
            row = self.one_row()
            self.wait_for(lambda: turn.done)
        self.assertEqual((word, "none"), (row["speech_error"], row["phone_pcm"]))
        self.assertGreater(row["reply_chars"], 0)
        self.assertEqual(1, len(self.lines(log)))
        self.assertRegex(self.lines(log)[0], r"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d voice: ")
        self.assertTrue(self.lines(log)[0].endswith("the reply of %s was not spoken: %s" % (turn.id, word)))
        kept = (self.bridge.STATE_DIR / "diagnostics" / "voice-latency.jsonl").read_text() + log.getvalue()
        for private in ("hear", "next", "café"):
            self.assertNotIn(private, kept)
        if audio and word != "stopped":
            frames = []
            while not frames or frames[-1]["type"] != "turn_end":
                kind, data = self.next_frame(audio)
                self.assertEqual(1, kind)
                frames += [data] if data["type"] != "keepalive" else []
            self.assertEqual(["sentence_start"] * sentences + ["turn_end"], [f["type"] for f in frames])

    def test_timeout(self):
        self.enterContext(patch.object(voice, "SPEECH_WAIT", 0.4))
        self.silent("timeout", prepare=lambda _: setattr(self.fake, "cold_s", 60.0))

    def test_refused(self):
        self.silent("refused", prepare=lambda session: setattr(session, "service", voice.SpeechService(closed_port())))

    def test_status(self):
        self.fake.fail_text = True
        self.silent("status")

    def test_stream(self):
        self.fake.truncate_audio = True
        self.silent("stream", sentences=1)

    def test_stopped(self):
        def barge(path):
            self.wait_for(lambda: self.texts())
            self.assertEqual(200, self.req("POST", path + "/barge", {})[0])
        self.silent("stopped", during=barge, prepare=lambda _: setattr(self.fake, "cold_s", 60.0))

    def test_stopped_while_it_waited_behind_another(self):
        path, session = self.create()
        self.warmed()
        self.fake.cold_s = 60.0
        with redirect_stderr(StringIO()) as log:
            turns = [self.turn(session, sid=sid) for sid in ("one", "two")]
            self.wait_for(lambda: self.texts() and all(turn.done for turn in turns))
            self.assertEqual(200, self.req("POST", path + "/barge", {})[0])
            self.wait_for(lambda: len(self.latency_rows()) == 2)
        self.assertEqual(["stopped"] * 2, [row["speech_error"] for row in self.latency_rows()])
        self.assertEqual({turn.id for turn in turns}, {line.split()[6] for line in self.lines(log)})

    def test_unread(self):
        self.silent("unread", read=False)

    def test_empty(self):
        self.fake.transform = lambda text: ""
        self.silent("empty")

    def test_a_spoken_reply_says_nothing_and_one_that_breaks_off_says_so(self):
        path, session = self.create()
        audio = self.audio(path)
        with redirect_stderr(StringIO()) as log:
            self.assertEqual((REPLY, 2), self.heard(audio, self.turn(session))[:2])
            self.assertNotIn("speech_error", self.one_row())
            self.assertEqual([], self.lines(log))
            self.fake.truncate_at = 1
            turn = self.turn(session, sid="again")
            said, pcm, _ = self.heard(audio, turn)
            self.wait_for(lambda: len(self.latency_rows()) == 2)
        self.assertEqual((REPLY, 1), (said, pcm))
        row = self.latency_rows()[1]
        self.assertEqual(("stream", 2), (row["speech_error"], row["sentences"]))
        self.assertIn(row["phone_pcm"], ("queued", "written"))
        self.assertEqual(1, len(self.lines(log)))
        self.assertIn("the reply of %s was cut short: stream" % turn.id, self.lines(log)[0])


if __name__ == "__main__":
    unittest.main()
