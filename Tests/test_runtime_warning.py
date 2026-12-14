"""The phone must receive every guard on a large chat, including combined warnings."""
import _isolation
import asyncio
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_turns as turns


class RuntimeWarningTests(unittest.TestCase):
    def test_large_chat_warning_survives_bridge(self):
        from hermes_cli.model_selection_guards import SelectionContext, _context_cache_guard
        with patch("hermes_cli.model_selection_guards._context_cache_threshold", return_value=100000):
            warning = _context_cache_guard("deepseek-v4-1-flash-1017-uncensored", "venice", None,
                                           None, None, SelectionContext(180000, "z-ai/glm-5.3"))
        warnings = [{"kind": warning.kind, "message": warning.message, "title": warning.title}]
        response = {"status": "confirmation_required", "warnings": warnings, "confirm": "fixture",
                    "confirm_message": warning.message, "target_model": warning.model,
                    "target_provider": warning.provider}
        with patch.object(turns, "_resume", AsyncMock(return_value={"revision": 2, "execution_generation": 3})), \
             patch.object(turns, "_rpc", AsyncMock(return_value=response)):
            guard = asyncio.run(turns._mutate(None, "fixture", "model", {"model": warning.model}))
        self.assertEqual(guard["warnings"], warnings)
        self.assertEqual(guard["target_model"], warning.model)
        self.assertEqual(guard["token"], "fixture")

    def test_busy_pick_asks_viewers_at_claim_boundary(self):
        from types import SimpleNamespace
        from unittest.mock import Mock
        from gateway.session_deferred_pick import apply_deferred_pick
        from hermes_cli.model_selection_guards import SelectionContext, _context_cache_guard
        current = "z-ai/glm-5.3"
        target = "deepseek-v4-1-flash-1017-uncensored"
        with patch("hermes_cli.model_selection_guards._context_cache_threshold", return_value=100000):
            warning = _context_cache_guard(target, "venice", None, None, None, SelectionContext(180000, current))
        slot = {"payload": {"model": target, "provider": "venice"}, "application_id": "fixture"}
        store = Mock()
        stored = SimpleNamespace(pick=slot, stored="slot")
        session = SimpleNamespace(model=current, model_config={"provider": "venice"})
        # Older Hermes reads the store directly; newer Hermes awaits it through `store.aio`.
        store.runtime.deferred_pick.return_value = stored
        store.sessions.get.return_value = session
        store.aio.runtime.deferred_pick = AsyncMock(return_value=stored)
        store.aio.runtime.mark_deferred_pick_asked = AsyncMock()
        store.aio.runtime.forget_deferred_pick = AsyncMock()
        store.aio.sessions.get = AsyncMock(return_value=session)
        live = SimpleNamespace(event_stream=Mock(), reask_pick=False)
        result = {"status": "confirmation_required", "confirm": "fixture", "warnings": [
            {"kind": warning.kind, "message": warning.message, "title": warning.title}]}
        with patch("gateway.session_persistence.authority_persistence", return_value=store), \
             patch("gateway.session_deferred_pick._commit", AsyncMock(return_value=result)):
            asyncio.run(apply_deferred_pick(None, SimpleNamespace(session_id="chat"), live))
        args, kwargs = live.event_stream.publish.call_args
        self.assertEqual(kwargs["event_type"], "session.updated")
        self.assertEqual(args[1]["committed_model"], current)
        self.assertEqual(args[1]["payload"]["model"], target)
        asked = store.runtime.mark_deferred_pick_asked.call_count + store.aio.runtime.mark_deferred_pick_asked.await_count
        self.assertEqual(asked, 1)
        store.runtime.forget_deferred_pick.assert_not_called()
        store.aio.runtime.forget_deferred_pick.assert_not_awaited()


class SmartTests(unittest.TestCase):
    def test_threshold_and_warning_types(self):
        import bridge_model_guard as guards
        guard = {"scope": "session", "token": "bound", "warnings": [{"kind": "context_cache"}]}
        self.assertFalse(guards.automatic(guard, "smart", 0.5))
        self.assertTrue(guards.automatic(guard, "always", 0.5))
        for estimate, expected in ((0.03, True), (0.5, False), (0.51, False)):
            self.assertEqual(guards.automatic(dict(guard, estimated_usd=estimate), "smart", 0.5), expected)
        self.assertFalse(guards.automatic(dict(guard, estimated_usd=0.03), "ask", 0.5))
        self.assertFalse(guards.automatic(dict(guard, estimated_usd=0.03), "smart", 10 ** 400))
        self.assertFalse(guards.automatic(dict(guard, estimated_usd="0.03"), "smart", 0.5))
        for kind in ("data_policy", "cost", "future"):
            self.assertFalse(guards.automatic(dict(guard, warnings=[{"kind": kind}]), "always", 1))
            self.assertFalse(guards.automatic(dict(guard, warnings=guard["warnings"] + [{"kind": kind}]), "always", 1))

    def test_malformed_context_size_keeps_confirmation_without_cost_estimate(self):
        import bridge_model_guard as guards
        for size in (",,", "9" * 5000):
            guard = guards.confirmation({"confirm": "bound", "warnings": [
                {"kind": "context_cache", "message": f"Chat holds ~{size} tokens of context."}]})
            self.assertEqual(guard["token"], "bound")
            self.assertNotIn("context_tokens", guard)


class RetryTests(unittest.IsolatedAsyncioTestCase):
    async def test_lost_mutation_ack_replays_identical_receipt(self):
        rpc = AsyncMock(side_effect=[TimeoutError(), {"status": "applied"}])
        with patch.object(turns, "_resume", AsyncMock(return_value={"revision": 7, "execution_generation": 3})), \
             patch.object(turns, "_rpc", rpc):
            await turns._mutate(None, "chat", "model", {"model": "target"})
        self.assertEqual(rpc.await_args_list[0], rpc.await_args_list[1])

    async def test_unavailable_then_ready(self):
        from contextlib import asynccontextmanager
        attempts = []
        @asynccontextmanager
        async def connect(home):
            attempts.append(home)
            if len(attempts) == 1:
                raise turns.TurnError("busy", 503)
            yield None
        with patch.object(turns, "connect", connect), patch.object(turns, "_session_setting", return_value={}), \
             patch.object(turns, "_apply", AsyncMock(return_value={"model": {"status": "applied"}})):
            result = await turns._set_runtime(Path("."), "chat", {"model": "target"}, None)
        self.assertEqual(result["model"]["status"], "applied")
        self.assertEqual(len(attempts), 2)

    async def test_guarded_message_resumes_after_confirmed_mutation(self):
        from contextlib import asynccontextmanager
        turn = turns.Turn("default", Path("."), "message", "keep my exact text", {"model": "new"})
        guard = {"status": "confirmation_required", "token": "bound", "message": "Ask"}
        @asynccontextmanager
        async def connect(home):
            yield None
        apply = AsyncMock(side_effect=[{"model": guard}, {"model": {"status": "applied"}}])
        with patch.object(turns, "_session_setting", return_value={"model": "old"}), \
             patch.object(turns, "connect", connect), patch.object(turns, "_apply", apply):
            message = asyncio.create_task(turns._prepare_pick(None, turn))
            async with asyncio.timeout(2):
                while not turns.runtime_state(turn.home, turn.sid).get("confirmation"):
                    await asyncio.sleep(0.01)
            self.assertFalse(message.done())
            await turns._set_runtime(turn.home, turn.sid, turn.choice, "bound")
            self.assertEqual((await message)["model"]["status"], "applied")
        self.assertEqual(turn.text, "keep my exact text")
        self.assertEqual(apply.await_args.kwargs["confirmation"], "bound")
        self.assertEqual(turn.runtime, {})

    async def test_new_picker_choice_releases_old_guard_without_resubmitting_it(self):
        from contextlib import asynccontextmanager
        turn = turns.Turn("default", Path("."), "superseded", "keep my text", {"model": "guarded"})
        guard = {"status": "confirmation_required", "token": "bound", "message": "Ask"}

        @asynccontextmanager
        async def connect(home):
            yield None

        mock_apply = AsyncMock(side_effect=[
            {"model": guard}, {"reasoning": {"status": "applied"}}, {"model": {"status": "applied"}}])
        with patch.object(turns, "_session_setting", return_value={"model": "old"}), \
             patch.object(turns, "connect", connect), patch.object(turns, "_apply", mock_apply):
            message = asyncio.create_task(turns._prepare_pick(None, turn))
            async with asyncio.timeout(2):
                while not turns.runtime_state(turn.home, turn.sid).get("confirmation"):
                    await asyncio.sleep(0.01)
            await turns._set_runtime(turn.home, turn.sid, {"effort": "high"}, None)
            self.assertEqual(turns.runtime_state(turn.home, turn.sid).get("confirmation"), guard)
            await turns._set_runtime(turn.home, turn.sid, {"model": "replacement"}, None)
            self.assertEqual(await asyncio.wait_for(message, timeout=2), {})
        self.assertEqual(turn.runtime, {})
        self.assertEqual(turns.runtime_state(turn.home, turn.sid), {})

    async def test_send_rejects_confirmation_without_token(self):
        turn = turns.Turn("default", Path("."), "missing-token", "keep my text", {"model": "guarded"})
        guard = {"status": "confirmation_required", "message": "Ask"}
        with patch.object(turns, "_session_setting", return_value={"model": "old"}), \
             patch.object(turns, "_apply", AsyncMock(return_value={"model": guard})):
            with self.assertRaisesRegex(turns.TurnError, "couldn't confirm"):
                await asyncio.wait_for(turns._prepare_pick(None, turn), 1)
        self.assertEqual(turns.runtime_state(turn.home, turn.sid), {})

    async def test_reselecting_committed_provider_supersedes_another_provider_for_same_model(self):
        from contextlib import asynccontextmanager

        @asynccontextmanager
        async def connect(home):
            yield None

        home, sid = Path("."), "provider-switch"
        current = {"model": "shared", "provider": "original"}
        key = str(home), sid
        apply = AsyncMock(return_value={"model": {"status": "applied"}})
        with patch.object(turns, "_RUNTIME_STATE", {key: {"pending": {"model": "shared", "provider": "other"}}}), \
             patch.object(turns, "_session_setting", return_value=current), patch.object(turns, "connect", connect), \
             patch.object(turns, "_apply", apply):
            await turns._set_runtime(home, sid, current, None)
            self.assertEqual(turns.runtime_state(home, sid), {})
        apply.assert_awaited_once_with(None, sid, current, confirmation=None)

    async def test_deferred_event_reaches_phone_and_refusal_clears_pending(self):
        from contextlib import asynccontextmanager
        from types import SimpleNamespace
        from unittest.mock import Mock
        choice = {"model": "deepseek", "provider": "venice"}
        client = SimpleNamespace(events=asyncio.Queue())
        @asynccontextmanager
        async def connect(home):
            yield client
        notify = Mock()
        for status in ("confirmation_required", "refused"):
            payload = {"target_model": "deepseek", "target_provider": "venice", "status": status,
                       "confirm": "bound", "warnings": [{"kind": "data_policy", "title": "Data sharing"}]}
            if status == "confirmation_required":
                wrong_provider = dict(payload, target_provider="other", confirm="unrelated")
                client.events.put_nowait({"params": {"type": "session.updated", "session_id": "chat", "payload": wrong_provider}})
                payload.update(target_model="resolved-deepseek", target_provider="resolved-venice",
                               payload={"model": "deepseek", "provider": "venice"})
            client.events.put_nowait({"params": {"type": "session.updated", "session_id": "chat", "payload": payload}})
            with patch.object(turns, "connect", connect), patch.object(turns, "RUNTIME_NOTIFY", notify), \
                 patch.object(turns, "_resume", AsyncMock(return_value={"session_id": "chat"})):
                await turns._observe_runtime(".", "chat", choice, "always", 1, "default")
            state = turns.runtime_state(".", "chat")
            if status == "confirmation_required":
                self.assertEqual(state["confirmation"]["token"], "bound")
                self.assertEqual(state["pending"], choice)
                notify.assert_called_once()
            else:
                self.assertNotIn("pending", state)
                self.assertIn("kept its current model", state["notice"])
        turns._RUNTIME_STATE.pop((".", "chat"), None)
