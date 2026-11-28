"""A queue poll that times out must let go of its gateway connection. The phone polls a chat's queue every few
seconds; while the gateway hung (bridge.log: dozens of "queue failed: TimeoutError" in a few minutes) each timed-out
poll left its coroutine, and its open gateway WebSocket, running on the turn loop."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import asyncio
import sys
import threading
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
            with self.assertRaises(TimeoutError):
                bt.queue_state("/nonexistent", "chat")
        self.assertTrue(opened.is_set())
        self.assertTrue(closed.wait(2), "the timed-out poll still holds its gateway connection")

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
