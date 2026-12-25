import http.client
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from contextlib import closing
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Status"))
import hermes_status_server as status_server
import bridge_agent_status
from hermes_status_server import parse_auth_list

# How deepwork.sh opens every prompt it sends; the brief follows the rule.
DEEPWORK = "# Deepwork run\nYou are a pinned deepwork worker. Do all of the work yourself.\n\n---\n\n"


class RunningAgentTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (self.home / "runtime").mkdir()
        self.enterContext(patch.object(status_server, "HOME", self.home))
        self.db = self.enterContext(closing(sqlite3.connect(self.home / "state.db")))
        self.db.executescript("""
            CREATE TABLE sessions (id TEXT PRIMARY KEY, session_key TEXT, source TEXT, title TEXT,
                model TEXT, billing_provider TEXT, model_config TEXT, parent_session_id TEXT,
                end_reason TEXT, ended_at REAL, started_at REAL, last_activity_at REAL, message_count INT, cwd TEXT);
            CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT);
            CREATE TABLE session_model_usage (session_id TEXT, model TEXT, billing_provider TEXT,
                task TEXT, last_seen REAL);
        """)
        self.now = time.time()

    def session(self, sid, *, key=None, title=None, source="local", parent=None, ended=None,
                model="openai/base", provider="openai", config=None, start=None, cwd=None):
        self.db.execute("INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                        (sid, key, source, title, model, provider, json.dumps(config), parent, ended,
                         self.now if ended else None, start or self.now, self.now, 2, cwd))

    def message(self, sid, content, role="user"):
        self.db.execute("INSERT INTO messages (session_id, role, content) VALUES (?,?,?)", (sid, role, content))

    def running(self, sid=None, *, surface="desktop", jobs=None, **metadata):
        if sid is not None:
            lease = {"session_id": sid, "surface": surface, "metadata": metadata, "started_at": self.now}
            (self.home / "runtime" / "active_sessions.json").write_text(json.dumps({"entries": [lease]}))
        self.db.commit()
        return status_server.agents_status(jobs or {})

    def default_model(self):
        (self.home / "config.yaml").write_text("model:\n  default: test/default\n  provider: default-provider\n")

    def run_lease(self, after=0.0):
        """The lease `hermes chat` takes: this process, under an id the session store never sees."""
        made_up = "20261224_164216_%06d" % round(after * 1000)
        return {"session_id": made_up, "surface": "cli", "metadata": {"live_session_id": made_up},
                "pid": os.getpid(), "started_at": self.now + after}

    def one_shot(self, sid, *, after=0.1, cwd=None, **fields):
        """The session the gateway opens for such a run, in the folder the run was started from."""
        self.session(sid, key="agent:main:local:dm:" + sid, source=fields.pop("source", "oneshot"),
                     start=self.now + after, cwd=cwd or os.getcwd(), **fields)

    def with_leases(self, *leases):
        (self.home / "runtime" / "active_sessions.json").write_text(json.dumps({"entries": leases}))
        self.db.commit()
        return status_server.agents_status({})

    def test_desktop_live_id_wins_over_older_row_sharing_lease_key(self):
        key = "agent:main:local:dm:local-route"
        self.session("previous", key=key, title="Previous chat", start=self.now - 10)
        self.session("stored-id", title="Actual chat")
        [chat] = self.running(key, live_session_id="stored-id")
        self.assertEqual((chat["session_id"], chat["title"]), ("stored-id", "Actual chat"))

    def test_gateway_key_and_untitled_compression_child_use_parent_title(self):
        key = "agent:main:bluebubbles:dm:42"
        self.session("root", key=key, title="Quarterly notes", source="bluebubbles",
                     ended="compression", start=self.now - 20)
        self.session("middle", title=" ", parent="root", ended="compression", start=self.now - 10)
        self.session("child", key=key, parent="middle", source="bluebubbles")
        [chat] = self.running(key, surface="gateway:bluebubbles", platform="bluebubbles", chat_id="42")
        self.assertEqual((chat["session_id"], chat["title"], chat["source_label"]),
                         ("child", "Quarterly notes", "iMessage"))

    def test_untitled_branch_uses_first_user_message_not_original_chat(self):
        self.session("original", title="Unrelated branch root")
        self.session("branch", title="  ", parent="original")
        self.message("branch", "Ignore this", role="assistant")
        self.message("branch", "  Compare\n the two schedules. ")
        self.message("branch", "Not the first request")
        [chat] = self.running("branch")
        self.assertEqual(chat["title"], "Compare the two schedules.")

    def test_missing_chat_uses_surface_and_no_model(self):
        self.default_model()
        [chat] = self.running("missing")
        self.assertIsNone(chat["session_id"])
        self.assertEqual((chat["title"], chat["model"], chat["provider"]), ("Desktop chat", None, None))

    def test_found_chat_with_no_call_yet_shows_the_bots_model(self):
        self.default_model()
        self.session("new", title="New chat", model=None, provider=None)
        [chat] = self.running("new")
        self.assertEqual((chat["session_id"], chat["model"], chat["provider"]),
                         ("new", "test/default", "default-provider"))

    def test_one_shot_run_shows_its_own_model_and_task_not_the_bots_default(self):
        self.default_model()
        self.one_shot("local-run", model="claude-opus-5-6", provider="anthropic")
        self.db.execute("INSERT INTO session_model_usage VALUES (?,?,?,?,?)",
                        ("local-run", "claude-opus-5-6", "anthropic", "", self.now + 5))
        self.message("local-run", DEEPWORK + "# Task ST: the list shows the wrong model\n\nOwner: him.\n")
        [run] = self.with_leases(self.run_lease())
        self.assertEqual((run["session_id"], run["title"], run["source"], run["source_label"]),
                         ("local-run", "Task ST: the list shows the wrong model", "oneshot", "CLI"))
        self.assertEqual((run["model"], run["provider"]), ("claude-opus-5-6", "anthropic"))

    def test_run_without_a_session_has_no_model_rather_than_the_bots_default(self):
        self.default_model()
        self.enterContext(patch.object(bridge_agent_status, "process_folder", return_value="/work/here", create=True))
        for case, fields in (("not opened yet", None), ("another folder", {"cwd": "/work/there"}),
                             ("opened before the run", {"cwd": "/work/here", "after": -5}),
                             ("already closed", {"cwd": "/work/here", "ended": "cli_close"}),
                             ("not from a command line", {"cwd": "/work/here", "source": "local"})):
            with self.subTest(case):
                if fields:
                    self.one_shot("local-" + case, model="test/other", title="Other", **fields)
                [run] = self.with_leases(self.run_lease())
                self.assertEqual((run["session_id"], run["title"], run["model"], run["provider"]),
                                 (None, "CLI", None, None))

    def test_runs_started_together_in_one_folder_show_once_each(self):
        """Real pairs start 10 ms apart on different models. Each session must show with its own model."""
        self.one_shot("local-a", after=0.10, model="test/a", title="A")
        self.one_shot("local-b", after=0.12, model="test/b", title="B")
        runs = self.with_leases(self.run_lease(), self.run_lease(0.01))
        self.assertEqual(sorted((r["session_id"], r["title"], r["model"]) for r in runs),
                         [("local-a", "A", "test/a"), ("local-b", "B", "test/b")])

    def test_run_still_waiting_for_its_session_does_not_take_a_later_runs(self):
        self.one_shot("local-later", after=5.1, model="test/later")
        waiting, later = self.with_leases(self.run_lease(), self.run_lease(5))
        self.assertEqual((waiting["session_id"], waiting["model"]), (None, None))
        self.assertEqual((later["session_id"], later["model"]), ("local-later", "test/later"))

    def test_finished_run_in_the_same_folder_is_not_shown_for_a_running_one(self):
        self.one_shot("local-done", after=0.1, model="test/done", ended="cli_close")
        self.one_shot("local-live", after=0.2, model="test/live")
        [run] = self.with_leases(self.run_lease())
        self.assertEqual((run["session_id"], run["model"]), ("local-live", "test/live"))

    def test_compacted_run_is_followed_to_its_current_session(self):
        self.one_shot("local-run", ended="compression", title="Long run")
        self.one_shot("local-next", after=60, parent="local-run", model="test/next")
        [run] = self.with_leases(self.run_lease())
        self.assertEqual((run["session_id"], run["title"], run["model"]), ("local-next", "Long run", "test/next"))

    def test_busy_or_older_store_leaves_the_run_unmatched_without_an_error(self):
        self.default_model()
        self.one_shot("local-run", model="test/run")
        with patch.object(bridge_agent_status.AgentSessions, "by_id", return_value={}):
            [run] = self.with_leases(self.run_lease())
        self.assertEqual((run["session_id"], run["title"], run["model"]), (None, "CLI", None))
        self.db.execute("ALTER TABLE sessions DROP COLUMN cwd")
        [run] = self.with_leases(self.run_lease())
        self.assertEqual((run["session_id"], run["title"], run["model"]), (None, "CLI", None))

    def test_gateways_own_lease_on_a_run_is_not_a_second_row(self):
        self.one_shot("local-run", title="Run")
        key = "agent:main:local:dm:local-run"
        gateway = {"session_id": key, "surface": "gateway:local", "started_at": self.now + 0.5,
                   "metadata": {"platform": "local", "live_session_id": key, "chat_id": "local-run"}}
        for leases in ((self.run_lease(), gateway), (gateway, self.run_lease())):
            [run] = self.with_leases(*leases)
            self.assertEqual((run["session_id"], run["surface"], run["source_label"]), ("local-run", "cli", "CLI"))
        [alone] = self.with_leases(gateway)
        self.assertEqual((alone["session_id"], alone["title"]), ("local-run", "Run"))

    def test_a_poll_opens_the_store_once_read_only_and_closes_it(self):
        """Opening a store reads its whole schema: over 1 ms on a real one, and the list is polled every few seconds."""
        opened = []

        def connect(target, **options):
            opened.append((target, sqlite3.connect(target, **options)))
            return opened[-1][1]

        # Swapped in this module only: other tests leave threads behind that open stores of their own.
        self.enterContext(patch.object(bridge_agent_status, "sqlite3",
                                       SimpleNamespace(**{**vars(sqlite3), "connect": connect})))
        for n in range(3):
            self.one_shot("local-%d" % n, after=n + 0.1)
        self.assertEqual(len(self.with_leases(*(self.run_lease(n) for n in range(3)))), 3)
        [(target, con)] = opened
        self.assertTrue(target.endswith("/state.db?mode=ro"), target)
        with self.assertRaises(sqlite3.ProgrammingError):
            con.execute("SELECT 1")

    def test_one_shot_title_is_the_task_then_the_folder(self):
        rules = "## Working method (read this first)\n\n- Be brief.\n\n"
        for prompt, title in ((DEEPWORK + "# Task: one\n\nBody", "Task: one"),
                              (DEEPWORK + rules + "# Task B1: the engine\n\nBody", "Task B1: the engine"),
                              (DEEPWORK + rules, "Working method (read this first)"),
                              ("\n  Reply with   exactly: OK\nand nothing else", "Reply with exactly: OK"),
                              (DEEPWORK, "standby-b1"), (None, "standby-b1"), ("x" * 200, "x" * 87 + "…")):
            self.assertEqual(bridge_agent_status.one_shot_title(prompt, "/work/standby-b1"), title)
        self.assertIsNone(bridge_agent_status.one_shot_title("", None))
        self.one_shot("local-run", title="Named by hand")
        self.message("local-run", "Something else")
        self.assertEqual(self.with_leases(self.run_lease())[0]["title"], "Named by hand")

    @unittest.skipIf(os.name == "nt", "Windows does not say which folder a process runs in")
    def test_process_folder_is_read_from_the_running_process(self):
        folder = os.path.realpath(self.home)
        child = subprocess.Popen([sys.executable, "-c", "import sys; sys.stdin.read()"], cwd=folder,
                                 stdin=subprocess.PIPE)
        self.addCleanup(child.communicate)
        self.assertEqual(bridge_agent_status.process_folder(child.pid), folder)
        child.communicate()
        self.assertIsNone(bridge_agent_status.process_folder(child.pid))
        self.assertIsNone(bridge_agent_status.process_folder(None))

    def test_phone_turn_on_a_chat_the_store_lacks_has_no_model(self):
        payload = {"bots": [{"id": "default", "model": "test/default", "provider": "default-provider"}]}
        turn = {"profile": "default", "session_id": "unknown", "done": False, "age": 1, "started_at": self.now}
        [phone] = bridge_agent_status.with_phone_turns(payload, [turn], lambda _: self.home)["agents"]
        self.assertEqual((phone["title"], phone["model"], phone["provider"]), ("Phone chat", None, None))

    def test_live_model_prefers_lease_then_current_chat_usage_not_title_generator(self):
        self.session("chat", config={"gateway_runtime": {"model": "runtime", "provider": "route"}})
        self.db.executemany("INSERT INTO session_model_usage VALUES (?,?,?,?,?)", [
            ("chat", "actual", "actual-provider", "", self.now + 1),
            ("chat", "aux", "aux-provider", "title_generation", self.now + 2),
        ])
        [chat] = self.running("chat", model="override", provider="override-provider")
        self.assertEqual((chat["model"], chat["provider"]), ("override", "override-provider"))
        [chat] = self.running("chat")
        self.assertEqual((chat["model"], chat["provider"]), ("actual", "actual-provider"))

    def test_nested_subagents_resolve_the_chat_and_keep_their_own_goals(self):
        self.session("root", title="Plan the release", ended="compression")
        self.session("child", parent="root")
        self.session("worker", source="subagent", title="Subagent: Run checks", parent="child")
        self.session("nested", source="subagent", parent="worker", model="test/worker", provider="test")
        self.message("nested", "Verify the simulator build.")
        agents = {a["session_id"]: a for a in self.running()}
        self.assertEqual(agents["worker"]["title"], "Run checks")
        self.assertEqual((agents["nested"]["kind"], agents["nested"]["title"], agents["nested"]["parent_title"],
                          agents["nested"]["model"], agents["nested"]["provider"]),
                         ("subagent", "Verify the simulator build.", "Plan the release", "test/worker", "test"))

    def test_phone_turn_without_a_lease_uses_the_same_chat_title_and_model(self):
        from bridge_agent_status import with_phone_turns

        self.session("phone-session", title="Phone planning",
                     config={"gateway_runtime": {"model": "routed", "provider": "provider"}})
        self.db.execute("INSERT INTO session_model_usage VALUES (?,?,?,?,?)",
                        ("phone-session", "older-route", "older", "", self.now - 10))
        payload = {"agents": self.running(), "bots": [{"id": "default"}]}
        turn = {"profile": "default", "session_id": "phone-session", "done": False, "age": 5,
                "started_at": self.now}
        [phone] = with_phone_turns(payload, [turn, turn], lambda _: self.home)["agents"]
        self.assertEqual((phone["kind"], phone["title"], phone["model"], phone["provider"], phone["source_label"]),
                         ("phone", "Phone planning", "routed", "provider", "Phone"))
        self.assertEqual(payload["bots"][0]["running"], 1)

    def test_untitled_cli_with_no_messages_uses_surface(self):
        self.session("cli-id", source="cli")
        [chat] = self.running("cli-id", surface="cli")
        self.assertEqual(chat["title"], "CLI")

    def test_compression_title_fallback_uses_root_user_text(self):
        self.session("root", ended="compression")
        self.session("child", parent="root")
        self.message("root", "\t \n")
        self.message("root", "Find the best checklist.")
        self.message("child", "[Conversation summary]")
        [chat] = self.running("child")
        self.assertEqual(chat["title"], "Find the best checklist.")

    def test_stdlib_map_yaml_null_and_root_comment(self):
        for value in ("null", "~", "NULL"):
            self.assertEqual({"model": "", "model_provider": "other"}, status_server._root_map(
                "cron:\n  model: %s\n# comment\n  model_provider: other\n" % value, "cron"))

    def test_cron_uses_configured_job_model(self):
        job = {"profile": "default", "id": "job", "model": "test/cron", "provider": "test"}
        [cron] = self.running(jobs={"jobs": [job], "live": [{"profile": "default", "job_id": "job"}]})
        self.assertEqual((cron["kind"], cron["model"], cron["provider"]), ("cron", "test/cron", "test"))

    def test_cron_without_a_job_model_runs_on_the_bots_cron_model_not_its_chat_model(self):
        (self.home / "config.yaml").write_text(
            "model:\n  default: test/chat\n  provider: chat\n"
            "cron:\n  catch_up_missed: true  # a comment after a value\n\n"
            "  model: test/cheap\n  model_provider: cheap\n  nested:\n    model: wrong\nterminal:\n  backend: local\n")
        jobs = {"jobs": [{"profile": "default", "id": "job"}], "live": [{"profile": "default", "job_id": "job"}]}
        [cron] = self.running(jobs=jobs)
        self.assertEqual((cron["kind"], cron["model"], cron["provider"]), ("cron", "test/cheap", "cheap"))

    def test_cron_falls_back_to_the_chat_model_when_the_bot_sets_no_cron_model(self):
        (self.home / "config.yaml").write_text(
            "model:\n  default: test/chat\n  provider: chat\ncron:\n  catch_up_missed: true\n")
        jobs = {"jobs": [{"profile": "default", "id": "job"}], "live": [{"profile": "default", "job_id": "job"}]}
        [cron] = self.running(jobs=jobs)
        self.assertEqual((cron["model"], cron["provider"]), ("test/chat", "chat"))

    def test_a_job_with_its_own_model_ignores_the_bots_cron_model(self):
        (self.home / "config.yaml").write_text("cron:\n  model: test/cheap\n  model_provider: cheap\n")
        job = {"profile": "default", "id": "job", "model": "test/cron", "provider": "test"}
        [cron] = self.running(jobs={"jobs": [job], "live": [{"profile": "default", "job_id": "job"}]})
        self.assertEqual((cron["model"], cron["provider"]), ("test/cron", "test"))


class ProviderTests(unittest.TestCase):
    def test_platform_report_from_previous_process_is_not_a_live_incident(self):
        from hermes_status_server import prior_platform_observation
        lifecycle = {"pid": 3, "phase": "running", "started_at": "2026-11-23T12:00:00+00:00"}
        stale = {"updated_at": "2026-04-28T12:00:00+00:00", "state": "retrying"}
        fresh = dict(stale, updated_at="2026-11-23T12:01:00+00:00")
        self.assertTrue(prior_platform_observation(stale, lifecycle, 3))
        self.assertFalse(prior_platform_observation(fresh, lifecycle, 3))
        self.assertFalse(prior_platform_observation(stale, lifecycle, 4))
        self.assertFalse(prior_platform_observation({}, lifecycle, 3))

    def test_labels_with_spaces_count_towards_the_pool(self):
        rows = ["openrouter (12 credentials):"]
        for i in range(12):
            rows.append(f"  #{i} Integration key {i} api_key id=fixture{i} priority={i}")
        self.assertEqual(len(parse_auth_list("\n".join(rows))["openrouter"]["credentials"]), 12)

    def test_ledger_aggregates_by_provider_and_skips_old_schemas(self):
        import sqlite3
        import tempfile
        from contextlib import closing
        from hermes_status_server import provider_ledger
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            old = root / "old"
            old.mkdir()
            (old / "state.db").touch()
            with closing(sqlite3.connect(root / "state.db")) as db, db:
                db.execute("CREATE TABLE session_model_usage(session_id,billing_provider,api_call_count,"
                           "input_tokens,output_tokens,last_seen)")
                db.executemany("INSERT INTO session_model_usage VALUES(?,?,?,?,?,?)",
                               [("1","test",1,50,4,10),("1","test",2,70,8,15),("2","",3,10,1,14)])
            data, scope = provider_ledger([("first",root),("alias",root),("old",old)])
            self.assertEqual(data["test"], dict(sessions=1,calls=3,input_tokens=120,output_tokens=12,last_seen=15))
            self.assertEqual(data["unattributed"]["calls"], 3)
            self.assertEqual(scope, dict(profiles_read=1, profiles_unavailable=1))

    def test_openrouter_deduplicates_and_labels_partial_readings(self):
        from unittest.mock import patch
        import hermes_status_server as server

        def check(url, key, **kwargs):
            if url.endswith("credits"):
                return {"data": {"total_credits": 10, "total_usage": 4}}
            if key == "unavailable":
                raise OSError()
            return {"data": {"usage_daily": 0, "usage_monthly": 2.5}}

        pool = {"credential_pool": {"openrouter": [{"access_token": s} for s in ["configured","unavailable"]]}}
        with patch.object(server, "env_value", return_value="configured"), patch.object(server, "read_json", return_value=pool), patch.object(server, "http_json", side_effect=check):
            data = server.openrouter_usage()
        self.assertEqual((data["keys_reporting"],data["key_count"]), (1,2))
        self.assertEqual(data["spend"]["usage_daily"], dict(usd=0,reporting=1))
        self.assertEqual(data["balance"]["remaining"], 6)
        self.assertNotIn("configured", str(data))

    def test_primary_provider_wins_over_nested_fallback(self):
        import tempfile
        from hermes_status_server import _model_default
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "config.yaml"
            p.write_text("model:\n  default: fast\n  fallbacks:\n    - provider: alternate\n  provider: primary\n")
            self.assertEqual(_model_default(p), ("fast","primary"))


class ModelDefaultCacheTests(unittest.TestCase):
    """Every status poll asks for every bot's default model; the config is parsed once per edit."""

    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        status_server._model_default_cache.clear()
        self.addCleanup(status_server._model_default_cache.clear)

    def test_parses_once_until_the_file_changes(self):
        cfg = self.home / "config.yaml"
        cfg.write_text("model:\n  default: alpha\n  provider: one\n")
        real = status_server._read_model_default
        with patch.object(status_server, "_read_model_default", side_effect=real) as read:
            self.assertEqual(status_server._model_default(cfg), ("alpha", "one"))
            self.assertEqual(status_server._model_default(cfg), ("alpha", "one"))
            self.assertEqual(read.call_count, 1)
            cfg.write_text("model:\n  default: beta-longer\n  provider: two\n")
            self.assertEqual(status_server._model_default(cfg), ("beta-longer", "two"))
            self.assertEqual(status_server._model_default(cfg), ("beta-longer", "two"))
            self.assertEqual(read.call_count, 2)

    def test_same_size_edit_is_still_seen(self):
        cfg = self.home / "config.yaml"
        cfg.write_text("model:\n  default: aaaa\n  provider: one\n")
        self.assertEqual(status_server._model_default(cfg), ("aaaa", "one"))
        stamp = cfg.stat().st_mtime_ns
        cfg.write_text("model:\n  default: bbbb\n  provider: one\n")
        os.utime(cfg, ns=(stamp + 1_000_000, stamp + 1_000_000))
        self.assertEqual(status_server._model_default(cfg), ("bbbb", "one"))

    def test_missing_file_is_empty_and_not_cached(self):
        cfg = self.home / "absent.yaml"
        self.assertEqual(status_server._model_default(cfg), ("", ""))
        self.assertNotIn(str(cfg), status_server._model_default_cache)
        cfg.write_text("model:\n  default: late\n  provider: p\n")
        self.assertEqual(status_server._model_default(cfg), ("late", "p"))


class VendorRouteTests(unittest.TestCase):
    """The server hands out exactly the two vendored Thermocline files and nothing else."""

    @classmethod
    def setUpClass(cls):
        from http.server import ThreadingHTTPServer
        cls.srv = ThreadingHTTPServer(("127.0.0.1", 0), status_server.Handler)
        cls.port = cls.srv.server_address[1]
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()
        cls.srv.server_close()

    def get(self, path):
        # http.client sends the path as given, so "../" is not tidied away before the server sees it.
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        try:
            conn.request("GET", path)
            r = conn.getresponse()
            return r.status, r.getheader("Content-Type"), r.read()
        finally:
            conn.close()

    def test_serves_the_two_vendored_files_with_their_content_types(self):
        vendor = Path(status_server.__file__).resolve().parent / "vendor" / "thermocline"
        for name, ctype in (("thermocline.css", "text/css"), ("thermocline-picker.js", "text/javascript")):
            code, got_type, body = self.get("/vendor/thermocline/" + name)
            self.assertEqual(code, 200, name)
            self.assertTrue(got_type.startswith(ctype), got_type)
            self.assertEqual(body, (vendor / name).read_bytes())

    def test_any_other_name_is_404(self):
        for path in ("/vendor/thermocline/VENDORED.txt", "/vendor/thermocline/", "/vendor/thermocline",
                     "/vendor/thermocline/nope.css", "/vendor/thermocline/thermocline.css/",
                     "/vendor/thermocline/Thermocline.css", "/vendor/hermes_status_server.py"):
            self.assertEqual(self.get(path)[0], 404, path)

    def test_traversal_attempts_are_404(self):
        for path in ("/vendor/thermocline/../hermes_status_server.py",
                     "/vendor/thermocline/../../Tests/test_status.py",
                     "/vendor/thermocline/..%2Fhermes_status_server.py",
                     "/vendor/thermocline/%2e%2e/dashboard.html",
                     "/vendor/thermocline/thermocline.css/../../dashboard.html",
                     "/vendor/thermocline//etc/passwd"):
            self.assertEqual(self.get(path)[0], 404, path)

    def test_dashboard_loads_nothing_from_another_host(self):
        html = self.get("/")[2].decode()
        self.assertNotIn("http://", html.replace("http://www.w3.org/2000/svg", ""))
        self.assertNotIn("https://", html)
        css = self.get("/vendor/thermocline/thermocline.css")[2].decode()
        self.assertNotIn("@import", css)
        self.assertNotIn("googleapis", css)
