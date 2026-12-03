import _isolation
import asyncio
import sys
import unittest
from contextlib import asynccontextmanager
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_turns as turns


@asynccontextmanager
async def fixture_connection(home):
    yield object()


class SessionActivityTests(unittest.IsolatedAsyncioTestCase):
    async def test_reconnect_reads_only_new_session_activity(self):
        def event(seq, action):
            args = {"name": "weather", "content": "private"}
            if action:
                args["action"] = action
            return {"type": "tool.start", "session_id": "chat", "seq": seq,
                    "payload": {"name": "skill_manage" if action else "skill_view",
                                "args": args, "preview": "private"}}
        frames = [event(1, None), event(2, "create"), event(3, "edit")]
        frames.append(dict(event(4, "edit"), session_id="other"))
        async def rpc(client, method, **params):
            self.assertEqual(method, "session.events.since")
            after = params["last_sequence"]
            return {"replay_epoch": "one", "last_sequence": 4, "snapshot_required": not params.get("replay_epoch"),
                    "events": [f for f in frames if f["seq"] > after],
                    "open_requests": [{"method": "clarify", "params": {"secret": "private"}}] if after == 0 else []}
        with patch.object(turns, "connect", fixture_connection), patch.object(turns, "_rpc", rpc):
            first = await turns.session_activity(None, "chat", None, 0)
            self.assertEqual([r["label"] for r in first["rows"]], ["read weather", "created weather", "updated weather"])
            self.assertTrue(first["pending"])
            self.assertNotIn("private", str(first))
            next_page = await turns.session_activity(None, "chat", first["epoch"], first["sequence"])
            self.assertEqual(next_page["rows"], [])
            self.assertFalse(next_page["pending"])

    async def test_stale_confirmation_returns_the_new_warning_without_another_write(self):
        rpc = AsyncMock(side_effect=[{"revision": 8, "execution_generation": 2},
                                     {"status": "confirmation_required", "confirm": "new", "confirm_message": "Changed"}])
        with patch.object(turns, "_rpc", rpc):
            result = await turns._apply(None, "chat", {"model": "big"}, confirmation="old")
        self.assertEqual(result["model"]["message"], "Changed")
        self.assertEqual(rpc.await_count, 2)
        self.assertEqual(rpc.await_args.kwargs["payload"]["confirm"], "old")

    async def test_phone_replays_missed_delta_once_before_live_completion(self):
        turn = turns.Turn("default", Path("."), "chat", "", {})
        turn.gateway_cursor = ("epoch", 9)
        turn.canonical_sid = turn.sid
        turn.admission, turn.generation = "phone", 4
        turn.ledger0 = {}
        def event(seq, admission, kind, payload):
            return dict(seq=seq, replay_epoch="epoch", session_id="chat", admission_id=admission,
                        execution_generation=4, type=kind, payload=payload)
        other = event(10, "desktop", "message.delta", {"text": "other reply"})
        missed = event(11, "phone", "message.delta", {"text": "backfilled"})
        end = event(12, "phone", "message.complete", {"outcome": "completed"})
        class Client:
            events = asyncio.Queue()
        client = Client()
        for frame in (missed, end):
            client.events.put_nowait({"method": "event", "params": frame})
        @asynccontextmanager
        async def connection(home):
            yield client
        rpc = AsyncMock(return_value={"events": [other, missed]})
        with patch.object(turns, "connect", connection), patch.object(turns, "_rpc", rpc), \
                patch.object(turns, "_resume", AsyncMock(return_value={"session_id": "chat"})), \
                patch.object(turns, "_recover_gap", AsyncMock(return_value=False)), \
                patch.object(turns.phone_context, "mark"):
            await turns._drive_connection(turn)
        rpc.assert_awaited_once_with(client, "session.events.since", session_id="chat",
                                     replay_epoch="epoch", last_sequence=9)
        self.assertEqual([e["delta"] for e in turn.events if e["event"] == "message.delta"], ["backfilled"])
        self.assertEqual(turn.gateway_cursor, ("epoch", 12))

    async def test_phone_send_never_confirms_warning(self):
        turn = turns.Turn("default", Path("."), "chat", "hello", {"model": "big"})
        rpc = AsyncMock(side_effect=[{"revision": 1, "execution_generation": 4},
                                     {"status": "confirmation_required", "confirm": "secret", "confirm_message": "Large context"}])
        with patch.object(turns, "_session_setting", return_value={}), patch.object(turns, "_rpc", rpc):
            sent = asyncio.create_task(turns._prepare_pick(object(), turn))
            async with asyncio.timeout(3):
                while not turns.runtime_state(turn.home, turn.sid).get("confirmation"):
                    await asyncio.sleep(0.01)
            self.assertFalse(sent.done())
            self.assertEqual(turn.text, "hello")
            await turns._keep_current(turn.home, turn.sid, "secret")
            self.assertEqual(await sent, {})
        self.assertEqual(rpc.await_count, 2)
        self.assertNotIn("confirm", rpc.await_args.kwargs["payload"])
