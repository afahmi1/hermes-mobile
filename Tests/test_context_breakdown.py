"""The context breakdown: the conversation split, scaling to Hermes's measured total, fixture chats (a compacted
one, an image-heavy one), the window lookup, the cache that keeps request threads free, and the compact action."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import http.client
import importlib
import json
import os
import sqlite3
import sys
import tempfile
import threading
import time
import unittest
from contextlib import closing
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "Bridge"), str(ROOT / "Status")]
import bridge_context as ctx  # noqa: E402

PHONE = ("[Prometheus phone] The user sent this message from the Prometheus app on their iPhone.\n"
         "- Lead with the answer.\nThis note covers this message only; don't mention it.")
SUMMARY = "[CONTEXT COMPACTION — REFERENCE ONLY] Earlier turns were compacted into the summary below. " + "s" * 4000


def call(cid, name, args):
    return {"id": cid, "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}


def chat():
    """A small chat: a phone message with an attached document, a tool loop, and a reply with thinking."""
    return [
        {"role": "user", "content": "hello " * 100 + "\n\n" + PHONE},
        {"role": "assistant", "content": "", "reasoning": "old thought " * 200,
         "tool_calls": [call("c1", "terminal", {"command": "ls"}), call("c2", "mcp__cua_driver__get_window_state", {})]},
        {"role": "tool", "tool_call_id": "c1", "content": "x" * 8000},
        {"role": "tool", "tool_call_id": "c2", "content": "y" * 400},
        {"role": "assistant", "content": "done " * 50},
        {"role": "user", "content": "[The user sent a text document: 'notes.txt'. Its content has been included below. "
                                    "The file is also saved at: /tmp/notes.txt]\n[Content of notes.txt]:\n" + "d" * 2000
                                    + "\n\nwhat do you think?"},
        {"role": "assistant", "content": "looks good", "reasoning_content": "fresh thought " * 100},
    ]


class SplitTests(unittest.TestCase):
    def test_categories_and_items(self):
        totals, items, summaries = ctx.split_conversation(chat(), image_cost=1000)
        self.assertEqual(summaries, 0)
        self.assertEqual(totals["tool_results"], 2000 + 100 + sum(
            ctx.tokens(json.dumps(a)) + ctx.tokens(n) for n, a in (("terminal", {"command": "ls"}),
                                                                   ("mcp__cua_driver__get_window_state", {}))))
        self.assertEqual(totals["thinking"], ctx.tokens("fresh thought " * 100))  # the old turn's thinking is gone
        self.assertGreater(totals["instructions"], 10)  # the phone note is harness instructions, not your words
        self.assertLess(totals["user"], ctx.tokens("hello " * 100) + 10)
        self.assertGreater(totals["attachments"], 500)  # the included document
        self.assertEqual(items[0], (2000, "terminal output", "tool_results"))
        self.assertIn(("attached document", "attachments"), [(i[1], i[2]) for i in items])
        labels = [i[1] for i in ctx.split_conversation(chat())[1]]
        self.assertNotIn("hello", " ".join(labels))  # labels only, never chat text

    def test_tool_names(self):
        self.assertEqual(ctx._tool_noun("mcp__cua_driver__click"), "cua driver tool")
        self.assertEqual(ctx._tool_noun("mcp_chrome_devtools_take_snapshot"), "chrome tool")
        self.assertEqual(ctx._tool_noun("browser_exec"), "browser")
        self.assertEqual(ctx._tool_noun("some_new_tool"), "some new tool")
        rows = [{"role": "tool", "tool_name": "read_file", "content": "z" * 400}]
        self.assertEqual(ctx.split_conversation(rows)[1][0][1], "file contents")

    def test_summary_and_images(self):
        rows = [{"role": "user", "content": SUMMARY, "_compressed_summary": True},
                {"role": "user", "content": [{"type": "text", "text": "look"},
                                             {"type": "image_url", "image_url": {"url": "data:image/png;base64,AAAA"}},
                                             {"type": "image_url", "image_url": {"url": "data:image/png;base64,BBBB"}}]},
                {"role": "assistant", "content": SUMMARY.replace("COMPACTION", "SUMMARY")}]
        totals, items, summaries = ctx.split_conversation(rows, image_cost=1500)
        self.assertEqual((summaries, totals["attachments"], totals["user"]), (2, 3000, 1))
        self.assertEqual(totals["summary"], ctx.tokens(SUMMARY) + ctx.tokens(SUMMARY.replace("COMPACTION", "SUMMARY")))
        self.assertEqual(sorted(i[1] for i in items[:4]), ["earlier summary", "earlier summary", "image", "image"])
        # A JSON-encoded parts list (how older rows store it) reads the same.
        encoded = [{"role": "user", "content": json.dumps(rows[1]["content"])}]
        self.assertEqual(ctx.split_conversation(encoded, image_cost=1500)[0]["attachments"], 3000)

    def test_tokens_matches_hermes_rule(self):
        self.assertEqual(ctx.tokens("abcd"), 1)
        self.assertEqual(ctx.tokens("abcde"), 2)
        self.assertEqual(ctx.tokens("日本語"), 3)
        self.assertEqual(ctx.tokens("é" * 4), 2)
        self.assertEqual(ctx.tokens(""), 0)


class BuildTests(unittest.TestCase):
    def test_scales_to_measured_total(self):
        fixed = ctx.gateway_fixed({"categories": [
            {"id": "system_prompt", "tokens": 6000}, {"id": "rules", "tokens": 4000},
            {"id": "tool_definitions", "tokens": 9000}, {"id": "mcp", "tokens": 1000},
            {"id": "skills", "tokens": 5000}, {"id": "memory", "tokens": 1000}, {"id": "conversation", "tokens": 99}]})
        self.assertEqual(fixed, {"instructions": 10000, "tools": 10000, "skills": 5000, "memory": 1000})
        payload = ctx.build(fixed, {"tool_results": 24000}, [(12000, "terminal output", "tool_results")], 0,
                            used=100000, window=200000, source="provider_usage", model="m")
        self.assertEqual(sum(c["tokens"] for c in payload["categories"]), 100000)
        self.assertEqual((payload["percent"], payload["measured"], payload["split_estimated"]), (50, True, True))
        self.assertEqual(payload["biggest"], [{"label": "terminal output", "category": "tool_results", "tokens": 24000}])
        self.assertEqual([c["id"] for c in payload["categories"]], ["instructions", "tools", "skills", "memory", "tool_results"])

    def test_estimate_and_unknown_window(self):
        payload = ctx.build({"instructions": 333}, {"user": 333, "replies": 334}, [], 0)
        self.assertEqual((payload["used"], payload["measured"], payload["source"]), (1000, False, "estimate"))
        self.assertIsNone(payload["percent"])
        self.assertIsNone(payload["window"])
        # A reading can't exceed its window: the excess is estimate drift.
        clamped = ctx.build({}, {"user": 300}, [], 0, used=500, window=400, source="provider_usage")
        self.assertEqual((clamped["used"], clamped["percent"]), (400, 100))
        empty = ctx.build({}, {}, [], 0, window=1000)
        self.assertEqual((empty["used"], empty["percent"], empty["categories"]), (0, 0, []))

    def test_anchor(self):
        rows = chat()
        config = {"_usage_anchor": {"prompt_tokens": 50000, "base_count": 5}}
        used, source = ctx.anchored_total(config, rows)
        self.assertEqual(source, "provider_usage_plus_estimate")
        self.assertGreater(used, 50000)
        self.assertEqual(ctx.anchored_total({"_usage_anchor": {"prompt_tokens": 9, "base_count": len(rows)}}, rows),
                         (9, "provider_usage"))
        self.assertIsNone(ctx.anchored_total({"_usage_anchor": {"prompt_tokens": 9, "base_count": 99}}, rows))
        self.assertIsNone(ctx.anchored_total(None, rows))

    def test_window_lookup(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory) / "profiles" / "work"
            home.mkdir(parents=True)
            (Path(directory) / "context_length_cache.yaml").write_text(
                "context_lengths:\n  glm-5@https://openrouter.ai/api/v1: 202752\n")
            (home / "models_dev_cache.json").write_text(json.dumps(
                {"anthropic": {"models": {"claude-x": {"limit": {"context": 200000}}}}}))
            routed = {"gateway_runtime": {"provider": "openrouter", "base_url": "https://openrouter.ai/api/v1/"}}
            self.assertEqual(ctx.window_for(home, "glm-5", routed), 202752)
            self.assertEqual(ctx.window_for(home, "claude-x", {"provider": "anthropic"}), 200000)
            self.assertEqual(ctx.window_for(home, "claude-x[1m]", {"provider": "anthropic"}), 1_000_000)
            self.assertIsNone(ctx.window_for(home, "mystery", {}))
            self.assertIsNone(ctx.window_for(home, None, {}))


def fixture_db(path):
    """A state.db with Hermes's columns: a chat compacted in place and continued, and an image-heavy chat."""
    db = sqlite3.connect(path)
    db.executescript("""
        CREATE TABLE sessions (id TEXT PRIMARY KEY, source TEXT, model TEXT, model_config TEXT, system_prompt TEXT,
            parent_session_id TEXT, started_at REAL, end_reason TEXT, system_prompt_hash TEXT);
        CREATE TABLE system_prompts (hash TEXT PRIMARY KEY, prompt TEXT);
        CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, role TEXT, content TEXT,
            tool_call_id TEXT, tool_calls TEXT, tool_name TEXT, reasoning TEXT, reasoning_content TEXT,
            reasoning_details TEXT, api_content TEXT, display_kind TEXT, active INTEGER DEFAULT 1,
            _compressed_summary INTEGER DEFAULT 0);
    """)
    prompt = "You are Hermes. " * 200 + "<available_skills>" + "skill line\n" * 300 + "</available_skills>"
    anchor = json.dumps({"provider": "anthropic", "_usage_anchor": {"prompt_tokens": 40000, "base_count": 2}})
    db.execute("INSERT INTO system_prompts VALUES ('h1', ?)", (prompt,))
    db.execute("INSERT INTO sessions VALUES ('old', 'desktop', 'claude-x', NULL, NULL, NULL, 1, 'compression', 'h1')")
    db.execute("INSERT INTO sessions VALUES ('compacted', 'desktop', 'claude-x', ?, NULL, 'old', 2, NULL, 'h1')", (anchor,))
    rows = [("old", "user", "first question", 1, 0), ("old", "assistant", "first answer", 1, 0),
            ("compacted", "user", "q " * 5000, 0, 0), ("compacted", "tool", "t" * 90000, 0, 0),
            ("compacted", "user", SUMMARY, 1, 1), ("compacted", "assistant", "after the summary", 1, 0),
            ("compacted", "user", "and now?", 1, 0), ("compacted", "assistant", "here", 1, 0)]
    db.executemany("INSERT INTO messages (session_id, role, content, active, _compressed_summary) VALUES (?, ?, ?, ?, ?)", rows)
    db.execute("INSERT INTO sessions VALUES ('photos', 'gui', 'claude-x', '{\"provider\": \"anthropic\"}', ?, NULL, 3, NULL, NULL)",
               ("Short prompt",))
    parts = [{"type": "text", "text": "what are these?"}] + [
        {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,/9j/"}} for _ in range(6)]
    db.execute("INSERT INTO messages (session_id, role, content) VALUES ('photos', 'user', ?)", (json.dumps(parts),))
    db.execute("INSERT INTO messages (session_id, role, content) VALUES ('photos', 'user', ?)",
               ("The user attached an image named \"IMG_1.HEIC\" (3 MB). Local file path: \"/tmp/IMG_1.jpg\"",))
    db.execute("INSERT INTO messages (session_id, role, content) VALUES ('photos', 'assistant', 'Six photos of a cat.')")
    db.commit()
    db.close()


class FixtureChatTests(unittest.TestCase):
    def setUp(self):
        self.tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.home = Path(self.tmp)
        (self.home / "models_dev_cache.json").write_text(json.dumps(
            {"anthropic": {"models": {"claude-x": {"limit": {"context": 200000}}}}}))
        fixture_db(self.home / "state.db")
        self.enterContext(patch.object(ctx, "hermes_history", return_value=None))  # the plain SQLite reader

    def test_compacted_chat(self):
        payload = ctx.compute(self.home, "old", use_gateway=False)  # an old id resolves to the live continuation
        self.assertEqual((payload["session_id"], payload["messages"], payload["summaries"]), ("compacted", 4, 1))
        ids = [c["id"] for c in payload["categories"]]
        self.assertEqual(ids[:2], ["instructions", "skills"])
        self.assertIn("summary", ids)
        self.assertNotIn("tool_results", ids)  # the 90k tool output was compacted away
        # Measured: Hermes's saved reading after two live rows, plus the two rows since it.
        self.assertTrue(payload["measured"])
        self.assertEqual(payload["source"], "provider_usage_plus_estimate")
        self.assertEqual(payload["used"], 40000 + ctx.tokens("and now?") + ctx.tokens("here"))
        self.assertEqual(sum(c["tokens"] for c in payload["categories"]), payload["used"])
        self.assertEqual((payload["window"], payload["percent"]), (200000, 20))
        self.assertEqual(payload["biggest"][0]["label"], "earlier summary")

    def test_image_heavy_chat(self):
        payload = ctx.compute(self.home, "photos", use_gateway=False)
        self.assertFalse(payload["measured"])
        by_id = {c["id"]: c["tokens"] for c in payload["categories"]}
        self.assertEqual(by_id["attachments"], 6 * ctx._image_cost() + ctx.tokens(
            "The user attached an image named \"IMG_1.HEIC\" (3 MB). Local file path: \"/tmp/IMG_1.jpg\""))
        self.assertEqual(max(by_id, key=by_id.get), "attachments")
        self.assertEqual([b["label"] for b in payload["biggest"]], ["image"] * 5)
        self.assertEqual(payload["used"], sum(by_id.values()))

    def test_missing_chat(self):
        self.assertIsNone(ctx.compute(self.home, "nope", use_gateway=False))
        self.assertIsNone(ctx.compute(self.home / "elsewhere", "photos", use_gateway=False))

    def test_sqlite_uri_with_literal_reserved_characters(self):
        db_path = self.home / "bot #2?.db"
        (self.home / "state.db").rename(db_path)
        self.assertEqual(ctx.sqlite_history(db_path, "old")[0], "compacted")

    def test_bounded_sqlite_history_does_not_reuse_an_anchor_from_full_history(self):
        with patch.object(ctx, "MAX_ROWS", 2), patch.object(ctx, "gateway_breakdown") as gateway:
            tip, rows, facts = ctx.sqlite_history(self.home / "state.db", "old")
            payload = ctx.compute(self.home, "old")
        self.assertEqual([row["content"] for row in rows], ["and now?", "here"])
        self.assertTrue(facts["truncated"])
        self.assertEqual(payload["session_id"], tip)
        self.assertFalse(payload["measured"])
        gateway.assert_not_called()

    def test_gateway_reading_wins(self):
        live = {"categories": [{"id": "system_prompt", "tokens": 1000}, {"id": "tool_definitions", "tokens": 3000}],
                "context_used": 150000, "context_max": 1000000, "context_source": "provider_usage",
                "model": "claude-x[1m]", "_running": True}
        with patch.object(ctx, "gateway_breakdown", return_value=live):
            payload = ctx.compute(self.home, "photos")
        self.assertEqual((payload["used"], payload["window"], payload["percent"]), (150000, 1000000, 15))
        self.assertEqual((payload["model"], payload["running"], payload["source"]), ("claude-x[1m]", True, "provider_usage"))
        self.assertIn("tools", [c["id"] for c in payload["categories"]])
        # Hermes's own local estimate is not a measurement.
        with patch.object(ctx, "gateway_breakdown", return_value=dict(live, context_source="local_estimate")):
            self.assertFalse(ctx.compute(self.home, "photos")["measured"])


def hermes_session_db():
    try:
        from hermes_state import SessionDB
        from persistence_assembly import open_persistence_reader  # noqa: F401
        from persistence.conversation.messages import ConversationRequest  # noqa: F401
        return SessionDB
    except ImportError:
        return None


class HermesNativeTests(unittest.TestCase):
    """Through Hermes's own storage interface, when this Python has it (the bridge's venv does)."""

    def test_native_history_matches(self):
        SessionDB = hermes_session_db()
        if SessionDB is None:
            self.skipTest("installed Hermes with the storage interface required")
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            with closing(SessionDB(home / "state.db")) as db:
                db.create_session("chat", source="cli", model="claude-x")
                db.append_message("chat", "user", "look at this " * 50)
                db.append_message("chat", "assistant", "", tool_calls=[call("k1", "terminal", {"command": "ls"})])
                db.append_message("chat", "tool", "z" * 12000, tool_call_id="k1", tool_name="terminal")
                db.append_message("chat", "assistant", "all done")
            loaded = ctx.hermes_history(home / "state.db", "chat")
            self.assertIsNotNone(loaded)
            tip, messages, facts = loaded
            self.assertEqual((tip, len(messages), facts["model"]), ("chat", 4, "claude-x"))
            payload = ctx.compute(home, "chat", use_gateway=False)
            self.assertEqual(payload["biggest"][0], {"label": "terminal output", "category": "tool_results", "tokens": 3000})
            self.assertFalse(ctx.hermes_history(home / "state.db", "missing"))
            with patch.object(ctx, "MAX_ROWS", 2):
                self.assertIsNone(ctx.hermes_history(home / "state.db", "chat"))
                self.assertEqual(ctx.compute(home, "chat", use_gateway=False)["messages"], 2)


class CacheTests(unittest.TestCase):
    def setUp(self):
        ctx._CACHE.clear()
        ctx._COMPACTIONS.clear()
        self.calls = 0

    def payload(self, *_):
        self.calls += 1
        return ctx.build({}, {"user": 10}, [], 0, window=100)

    def test_fresh_reading_is_reused(self):
        with patch.object(ctx, "_compute", self.payload):
            self.assertEqual(ctx.breakdown("p", "/h", "s1"), (202, {"pending": True}))  # a cold cache never waits
            status, body = ctx.breakdown("p", "/h", "s1", wait=2)
            again = ctx.breakdown("p", "/h", "s1")
        self.assertEqual((status, body["used"], body["stale"], again[0], self.calls), (200, 10, False, 200, 1))
        self.assertIn("can_compact", body)

    def test_slow_reading_answers_pending_then_serves(self):
        gate = threading.Event()

        def slow(*_):
            gate.wait(5)
            return self.payload()
        with patch.object(ctx, "_compute", slow):
            started = time.monotonic()
            status, body = ctx.breakdown("p", "/h", "s2", wait=0.2)
            self.assertLess(time.monotonic() - started, 2)  # the request thread is never held long
            self.assertEqual((status, body), (202, {"pending": True}))
            self.assertEqual(ctx.breakdown("p", "/h", "s2", wait=0)[0], 202)  # peek joins the same computation
            gate.set()
            status, body = ctx.breakdown("p", "/h", "s2", wait=2)
        self.assertEqual((status, body["used"]), (200, 10))

    def test_stale_reading_served_while_refreshing(self):
        ctx._CACHE[("p", "s3")] = (time.monotonic() - 60, self.payload())
        gate = threading.Event()
        with patch.object(ctx, "_compute", lambda *_: gate.wait(5) and self.payload()):
            status, body = ctx.breakdown("p", "/h", "s3", wait=0.1)
            future = ctx._FLIGHTS[("p", "s3")]
            gate.set()
            future.result(timeout=2)
        self.assertEqual((status, body["stale"]), (200, True))

    def test_failures(self):
        def boom(*_):
            raise RuntimeError("db locked")
        with patch.object(ctx, "_compute", boom):
            self.assertEqual(ctx.breakdown("p", "/h", "s4", wait=2)[0], 503)
            self.assertEqual(ctx.breakdown("p", "/h", "s4")[0], 503)
        with patch.object(ctx, "_compute", lambda *_: None):
            self.assertEqual(ctx.breakdown("p", "/h", "s5", wait=2)[0], 404)
            self.assertEqual(ctx.breakdown("p", "/h", "s5")[0], 404)

    def test_invalidating_during_read_does_not_publish_old_context(self):
        gate = threading.Event()
        with patch.object(ctx, "_compute", lambda *_: gate.wait(5) and self.payload()):
            self.assertEqual(ctx.breakdown("p", "/h", "old-context")[0], 202)
            future = ctx._FLIGHTS[("p", "old-context")]
            ctx.invalidate("p", "old-context")
            gate.set()
            self.assertIsNone(future.result(timeout=2))
        self.assertNotIn(("p", "old-context"), ctx._CACHE)
        with patch.object(ctx, "_compute", self.payload):
            self.assertEqual(ctx.breakdown("p", "/h", "old-context", wait=2)[0], 200)

    def test_context_reader_does_not_accept_an_unbounded_backlog(self):
        gate = threading.Event()
        with patch.object(ctx, "MAX_FLIGHTS", 1), patch.object(ctx, "_compute", lambda *_: gate.wait(5) and self.payload()):
            self.assertEqual(ctx.breakdown("p", "/h", "first")[0], 202)
            future = ctx._FLIGHTS[("p", "first")]
            try:
                self.assertEqual(ctx.breakdown("p", "/h", "first")[0], 202)
                self.assertEqual(ctx.breakdown("p", "/h", "second")[0], 503)
            finally:
                gate.set()
                future.result(timeout=2)

    def test_compact_runs_in_background_and_reports(self):
        gate = threading.Event()

        def fake(home, sid):
            gate.wait(5)
            return "done", "Compressed: 120 → 14 messages"
        with patch.object(ctx, "_gateway_compact", fake), patch.object(ctx, "_compute", self.payload):
            status, body = ctx.compact("p", "/h", "s6")
            self.assertEqual((status, body["compaction"]["state"]), (202, "running"))
            self.assertEqual(ctx.compact("p", "/h", "s6")[1]["compaction"]["state"], "running")  # no second run
            self.assertEqual(ctx.breakdown("p", "/h", "s6", wait=2)[1]["compaction"]["state"], "running")
            gate.set()
            for _ in range(100):
                if ctx._COMPACTIONS[("p", "s6")]["state"] != "running":
                    break
                time.sleep(0.02)
            body = ctx.breakdown("p", "/h", "s6", wait=2)[1]
        self.assertEqual(body["compaction"]["state"], "done")
        self.assertEqual(body["compaction"]["message"], "Compressed: 120 → 14 messages")
        ctx._COMPACTIONS[("p", "s6")]["at"] -= ctx.OUTCOME_SECONDS + 1  # an old outcome is no longer shown
        self.assertNotIn("compaction", ctx.breakdown("p", "/h", "s6")[1])

    def test_compact_failure_is_reported(self):
        def fail(home, sid):
            raise OSError("gateway gone")
        with patch.object(ctx, "_gateway_compact", fail):
            ctx.compact("p", "/h", "s7")
            for _ in range(100):
                if ctx._COMPACTIONS[("p", "s7")]["state"] != "running":
                    break
                time.sleep(0.02)
        self.assertEqual(ctx._COMPACTIONS[("p", "s7")]["state"], "failed")
        self.assertIn("gateway gone", ctx._COMPACTIONS[("p", "s7")]["message"])

    def test_summary_line(self):
        self.assertEqual(ctx._summary_line({"summary": {"headline": "Compressed: 9 → 3"}}), "Compressed: 9 → 3")
        self.assertEqual(ctx._summary_line({"summary": {"lines": ["one", "two"]}}), "one")
        self.assertIsNone(ctx._summary_line({}))


class GatewayCompactTests(unittest.TestCase):
    """The compact call itself, against a fake gateway client: fenced, refused while running, retried once."""

    def setUp(self):
        try:
            importlib.import_module("hermes_cli.gateway_client")
            self.turns = importlib.import_module("bridge_turns")
        except ImportError:
            self.skipTest("the gateway client needs Hermes's venv")

    def run_with(self, snapshots, results):
        sent = []

        class Client:
            async def rpc(self, method, **params):
                if method == "session.resume":
                    return snapshots.pop(0)
                sent.append((method, params))
                outcome = results.pop(0)
                if isinstance(outcome, Exception):
                    raise outcome
                return outcome

        class Door:
            async def __aenter__(self):
                return Client()

            async def __aexit__(self, *exc):
                return False
        with patch.object(self.turns, "connect", lambda home: Door()):
            return ctx.gateway_compact(Path("/h"), "chat"), sent

    def test_fenced_compress(self):
        snap = {"session_id": "chat", "revision": 7, "execution_generation": 2, "running": False}
        outcome, sent = self.run_with([snap], [{"status": "committed", "summary": {"headline": "Compressed: 80 → 9"}}])
        self.assertEqual(outcome, ("done", "Compressed: 80 → 9"))
        method, params = sent[0]
        self.assertEqual((method, params["operation"], params["payload"]), ("session.mutate", "compress", {}))
        self.assertEqual((params["expected_revision"], params["expected_generation"]), (7, 2))

    def test_refused_while_running(self):
        outcome, sent = self.run_with([{"session_id": "chat", "running": True}], [])
        self.assertEqual((outcome[0], sent), ("refused", []))

    def test_noop_and_conflict_retry(self):
        snap = {"session_id": "chat", "revision": 1, "execution_generation": 1}
        outcome, _ = self.run_with([snap], [{"status": "noop"}])
        self.assertEqual(outcome[0], "noop")
        from hermes_cli.gateway_client import GatewayRPCError
        outcome, sent = self.run_with([snap, dict(snap, revision=2)],
                                      [GatewayRPCError("revision_conflict"), {"status": "committed"}])
        self.assertEqual((outcome[0], len(sent), sent[1][1]["expected_revision"]), ("done", 2, 2))

    def test_conflict_retry_rechecks_running_state_and_canonical_session(self):
        from hermes_cli.gateway_client import GatewayRPCError
        snap = {"session_id": "chat", "revision": 1, "execution_generation": 1}
        conflict = GatewayRPCError("revision_conflict")
        outcome, sent = self.run_with([snap, dict(snap, running=True)], [conflict])
        self.assertEqual((outcome[0], len(sent)), ("refused", 1))
        outcome, sent = self.run_with([snap, dict(snap, session_id="tip", revision=2)],
                                      [conflict, {"status": "committed"}])
        self.assertEqual((outcome[0], sent[1][1]["session_id"]), ("done", "tip"))


class HttpTests(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.home = Path(directory)
        self.enterContext(patch.dict(os.environ, HERMES_HOME=directory, HERMES_MOBILE_OWNER_MANAGED="1"))
        self.b = importlib.import_module("hermes_mobile_bridge")
        if self.b.turns is None:
            self.skipTest("the chat routes need the turn engine (Hermes's venv)")
        self.enterContext(patch.object(self.b, "STATE_DIR", self.home / "mobile"))
        self.enterContext(patch.object(self.b, "HERMES", self.home))
        self.enterContext(patch.object(self.b, "SECRET", os.urandom(32)))
        self.enterContext(patch.object(self.b, "profile_ids", return_value=["default"]))
        self.enterContext(patch.object(self.b, "profile_home", return_value=self.home))
        server = ThreadingHTTPServer(("127.0.0.1", 0), self.b.H)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.server = server
        self.owner = self.b.make_token("Host", owner=True)
        ctx._CACHE.clear()
        ctx._COMPACTIONS.clear()

    def request(self, method, path, data=None):
        with closing(http.client.HTTPConnection(*self.server.server_address, timeout=10)) as client:
            client.request(method, path, json.dumps(data) if data is not None else None,
                           {"Authorization": "Bearer " + self.owner})
            response = client.getresponse()
            return response.status, json.loads(response.read())

    def test_routes(self):
        self.assertIn(ctx.FEATURE, self.request("GET", "/m/capabilities")[1]["features"])
        seen = []

        def fake(home, sid):
            seen.append((Path(home), sid))
            return ctx.build({"instructions": 100}, {"user": 100}, [], 0, window=1000)
        with patch.object(ctx, "_compute", fake):
            started = time.monotonic()
            self.assertEqual(self.request("GET", "/m/chat/default/chat-1/context"), (202, {"pending": True}))
            self.assertLess(time.monotonic() - started, 2)
            for _ in range(100):
                status, body = self.request("GET", "/m/chat/default/chat-1/context")
                if status == 200:
                    break
                time.sleep(0.02)
            self.assertEqual((status, body["percent"], seen), (200, 20, [(self.home, "chat-1")]))
        with patch.object(ctx, "_gateway_compact", lambda home, sid: ("done", "ok")):
            status, body = self.request("POST", "/m/chat/default/chat-1/context/compact", {})
            self.assertEqual((status, body["compaction"]["state"]), (202, "running"))
        self.assertEqual(self.request("GET", "/m/chat/nobody/chat-1/context")[0], 404)
        self.assertEqual(self.request("GET", "/m/chat/default/bad%20id/context")[0], 400)
        self.assertEqual(self.request("DELETE", "/m/chat/default/chat-1/context")[0], 405)


if __name__ == "__main__":
    unittest.main()
