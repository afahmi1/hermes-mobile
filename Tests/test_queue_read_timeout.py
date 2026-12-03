"""A queue poll that times out must let go of its gateway connection. The phone polls a chat's queue every few
seconds; while the gateway hung (bridge.log: dozens of "queue failed: TimeoutError" in a few minutes) each timed-out
poll left its coroutine, and its open gateway WebSocket, running on the turn loop."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import asyncio
import sys
import threading
import time
import unittest
from contextlib import asynccontextmanager
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_turns as bt


class QueueReadTimeoutTest(unittest.TestCase):
    def hanging_gateway(self):
        opened, closed = threading.Event(), threading.Event()

        @asynccontextmanager
        async def connect(home):
            opened.set()
            try:
                yield object()
            finally:
                closed.set()

        async def resume(c, sid):
            await asyncio.sleep(3600)  # the gateway never answers

        return connect, resume, opened, closed

    def test_a_timed_out_queue_poll_closes_its_connection(self):
        connect, resume, opened, closed = self.hanging_gateway()
        with patch.object(bt, "connect", connect), patch.object(bt, "_resume", resume), \
                patch.object(bt, "QUEUE_READ_TIMEOUT", 0.2):
            with self.assertRaises(bt.TurnError):
                bt.queue_state("/nonexistent", "chat")
        self.assertTrue(opened.is_set())
        self.assertTrue(closed.wait(2), "the timed-out poll still holds its gateway connection")

    def setUp(self):
        bt._QUEUE_DOWN.clear()
        bt._QUEUE_FLIGHTS.clear()
        self.addCleanup(bt._QUEUE_DOWN.clear)

    def test_polls_for_one_chat_share_a_single_gateway_read(self):
        opened, release = [], threading.Event()

        @asynccontextmanager
        async def connect(home):
            opened.append(home)
            yield object()

        async def resume(c, sid):
            while not release.is_set():
                await asyncio.sleep(0.01)
            return {"pending": [], "running": True}

        results = []
        with patch.object(bt, "connect", connect), patch.object(bt, "_resume", resume):
            polls = [threading.Thread(target=lambda: results.append(bt.queue_state("/home", "chat"))) for _ in range(6)]
            for t in polls:
                t.start()
            other = threading.Thread(target=lambda: results.append(bt.queue_state("/home", "another chat")))
            other.start()
            deadline = time.monotonic() + 2
            while len(opened) < 2 and time.monotonic() < deadline:
                time.sleep(0.01)
            release.set()
            for t in polls + [other]:
                t.join(3)
        self.assertEqual(7, len(results))
        self.assertTrue(all(r["running"] for r in results))
        self.assertEqual(2, len(opened), "six polls of one chat opened %d gateway connections" % (len(opened) - 1))
        self.assertEqual({}, bt._QUEUE_FLIGHTS)

    def test_a_silent_gateway_is_not_asked_again_for_a_few_seconds(self):
        connect, resume, opened, closed = self.hanging_gateway()
        calls = []

        @asynccontextmanager
        async def counting(home):
            calls.append(home)
            async with connect(home) as c:
                yield c

        with patch.object(bt, "connect", counting), patch.object(bt, "_resume", resume), \
                patch.object(bt, "QUEUE_READ_TIMEOUT", 0.2), patch.object(bt, "QUEUE_DOWN_SECONDS", 0.6):
            with self.assertRaises(bt.TurnError):
                bt.queue_state("/home", "chat")
            started = time.monotonic()
            with self.assertRaises(bt.TurnError) as refused:  # any chat of that bot, answered at once
                bt.queue_state("/home", "another chat")
            self.assertLess(time.monotonic() - started, 0.1)
            self.assertEqual(503, refused.exception.code)
            self.assertIn("Trying again", str(refused.exception))
            self.assertEqual(1, len(calls))
            # Another bot's gateway is its own question.
            with self.assertRaises(bt.TurnError):
                bt.queue_state("/other-bot", "chat")
            self.assertEqual(2, len(calls))
            time.sleep(0.65)
            with self.assertRaises(bt.TurnError):  # the window passed: the gateway is asked again
                bt.queue_state("/home", "chat")
            self.assertEqual(3, len(calls))

    def test_later_waiter_keeps_its_connection_after_first_times_out(self):
        connect, _, opened, closed = self.hanging_gateway()
        release = threading.Event()
        results = []

        async def resume(c, sid):
            while not release.is_set():
                await asyncio.sleep(0.005)
            return {"pending": [], "running": True}

        def poll():
            try:
                results.append(bt.queue_state("/home", "chat")["running"])
            except bt.TurnError as error:
                results.append(error.code)

        with patch.object(bt, "connect", connect), patch.object(bt, "_resume", resume), \
                patch.object(bt, "QUEUE_READ_TIMEOUT", 0.5):
            first = threading.Thread(target=poll)
            first.start()
            self.assertTrue(opened.wait(2))
            time.sleep(0.2)
            second = threading.Thread(target=poll)
            second.start()
            first.join(2)
            self.assertFalse(closed.is_set())
            release.set()
            second.join(2)
        self.assertEqual([503, True], results)
        self.assertTrue(closed.is_set())

    def test_a_refused_connection_marks_the_gateway_down_too(self):
        class GatewayClientError(Exception):
            pass

        @asynccontextmanager
        async def connect(home):
            raise GatewayClientError("Gateway connection failed; no local fallback")
            yield

        with patch.object(bt, "connect", connect):
            with self.assertRaises(bt.TurnError):
                bt.queue_state("/home", "chat")
            with self.assertRaises(bt.TurnError):
                bt.queue_state("/home", "chat")

    def test_an_action_that_times_out_keeps_running(self):
        """A queue action (cancel, edit, guide) may already have reached Hermes: it is not cut off mid-way."""
        done = threading.Event()

        async def action():
            await asyncio.sleep(0.4)
            done.set()

        with self.assertRaises(TimeoutError):
            bt.run(action(), timeout=0.1)
        self.assertTrue(done.wait(2))


if __name__ == "__main__":
    unittest.main()
