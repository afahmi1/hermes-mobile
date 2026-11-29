"""Hermes learns when a turn came from the phone.

The bridge leaves a marker for each turn it submits (Bridge/bridge_phone_context.py); the prometheus-phone Hermes
plugin (Bridge/hermes_plugin/prometheus-phone) turns a fresh marker into a short note for that turn only. These
tests drive both halves: the hook against real marker files and a real state.db, the turn engine against a fake
gateway, the installer and doctor against a sandbox Hermes home, and the plugin through Hermes's own loader.
"""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import asyncio
import importlib.util
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from contextlib import asynccontextmanager, closing
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

BRIDGE = Path(__file__).resolve().parents[1] / "Bridge"
sys.path.insert(0, str(BRIDGE))
import bridge_phone_context as phone  # noqa: E402
import bridge_turns as engine  # noqa: E402

PLUGIN_DIR = BRIDGE / "hermes_plugin" / "prometheus-phone"


def load_plugin():
    spec = importlib.util.spec_from_file_location("prometheus_phone_under_test", PLUGIN_DIR / "__init__.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


plugin = load_plugin()


def write_marker(directory, sid, key="turn_x", created=None, expires=None, **extra):
    now = time.time()
    created = now if created is None else created
    path = Path(directory) / ("%s.%s.json" % (sid, key))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"session_id": sid, "turn": key, "created": created,
                                "expires": now + 900 if expires is None else expires, **extra}))
    return path


def hook(sid, **kwargs):
    return plugin.phone_context(session_id=sid, task_id="t", turn_id="u", user_message="hi", conversation_history=[],
                                is_first_turn=False, model="m", platform="gui", sender_id="", **kwargs)


class HookTests(unittest.TestCase):
    def setUp(self):
        self.dir = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.object(plugin, "_marker_dirs", lambda: [self.dir]))
        self.enterContext(patch.object(plugin, "_hermes_home", lambda: self.home))

    def test_a_fresh_marker_gets_the_note_for_that_session_only(self):
        write_marker(self.dir, "20261129_101500_abc123")
        self.assertEqual(hook("20261129_101500_abc123"), {"context": plugin.PHONE_NOTE})
        self.assertIsNone(hook("20261129_101500_other0"))
        self.assertIsNone(hook(""))
        self.assertIsNone(hook(None))

    def test_no_marker_means_nothing(self):
        self.assertIsNone(hook("chat"))
        shutil.rmtree(self.dir)  # no folder at all: a Mac that never ran a phone turn
        self.assertIsNone(hook("chat"))

    def test_stale_and_impossible_markers_are_ignored(self):
        now = time.time()
        write_marker(self.dir, "expired", created=now - 1000, expires=now - 1)
        write_marker(self.dir, "future", created=now + 3600, expires=now + 4000)
        write_marker(self.dir, "forever", created=now - 10, expires=now + 30 * 86400)
        for sid in ("expired", "future", "forever"):
            self.assertIsNone(hook(sid), sid)

    def test_garbage_markers_never_raise(self):
        (self.dir / "bad.turn_a.json").write_text("{not json")
        (self.dir / "bin.turn_a.json").write_bytes(b"\xff\xfe\x00\x81")
        (self.dir / "list.turn_a.json").write_text("[1, 2]")
        (self.dir / "nofields.turn_a.json").write_text("{}")
        (self.dir / "words.turn_a.json").write_text(json.dumps({"session_id": "words", "created": "x", "expires": "y"}))
        (self.dir / "big.turn_a.json").write_text(json.dumps({"session_id": "big", "created": time.time(),
                                                             "expires": time.time() + 60, "pad": "x" * 9000}))
        (self.dir / "folder.turn_a.json").mkdir()
        (self.dir / "nodot.json").write_text("{}")
        (self.dir / ".json").write_text("{}")
        (self.dir / "liar.turn_x.json").write_text(json.dumps(
            {"session_id": "someone-else", "created": time.time(), "expires": time.time() + 60}))
        for sid in ("bad", "bin", "list", "nofields", "words", "big", "folder", "nodot", "", "liar"):
            self.assertIsNone(hook(sid), sid)

    def test_a_broken_environment_never_raises(self):
        write_marker(self.dir, "chat")
        with patch.object(plugin, "_marker_dirs", side_effect=RuntimeError("boom")):
            self.assertIsNone(hook("chat"))
        marker_file = self.home / "not-a-dir"
        marker_file.write_text("x")
        with patch.object(plugin, "_marker_dirs", lambda: [marker_file]):
            self.assertIsNone(hook("chat"))

    def test_the_note_is_plain_and_complete(self):
        note = plugin.PHONE_NOTE
        self.assertNotIn("\u2014", note)  # no em dashes
        self.assertLessEqual(len(note.splitlines()), 10)
        for claim in ("iPhone", "fenced code block", "inline code", "Quick Look", "MEDIA:", "::preview", "HTML"):
            self.assertIn(claim, note)

    # Compression: Hermes may continue the chat in a new session after the bridge resumed it.
    def state_db(self, rows):
        with closing(sqlite3.connect(self.home / "state.db")) as db, db:
            db.execute("CREATE TABLE sessions (id TEXT PRIMARY KEY, source TEXT, parent_session_id TEXT, end_reason TEXT)")
            db.executemany("INSERT INTO sessions VALUES (?,?,?,?)", rows)

    def test_a_compressed_continuation_of_a_phone_chat_gets_the_note(self):
        self.state_db([("phone", "gui", None, "compression"), ("cont", "gui", "phone", None),
                       ("older", "gui", None, "compression"), ("phone2", "gui", "older", "compression"),
                       ("cont2", "gui", "phone2", None)])
        write_marker(self.dir, "phone")
        write_marker(self.dir, "older")
        self.assertEqual(hook("cont"), {"context": plugin.PHONE_NOTE})
        self.assertEqual(hook("cont2"), {"context": plugin.PHONE_NOTE})  # two compressions deep

    def test_subagents_and_branches_of_a_phone_chat_do_not(self):
        self.state_db([("phone", "gui", None, None), ("sub", "subagent", "phone", None),
                       ("branch", "gui", "phone", None), ("compressed", "gui", None, "compression"),
                       ("sub2", "subagent", "compressed", None)])
        write_marker(self.dir, "phone")
        write_marker(self.dir, "compressed")
        for sid in ("sub", "branch", "sub2"):
            self.assertIsNone(hook(sid), sid)
        # Hermes passes a delegate child's parent as parent_session_id: that alone is never a phone turn.
        self.assertIsNone(hook("sub", parent_session_id="phone"))

    def test_a_damaged_state_db_never_raises(self):
        (self.home / "state.db").write_bytes(b"not sqlite at all" * 20)
        write_marker(self.dir, "phone")
        self.assertIsNone(hook("cont"))
        self.assertEqual(hook("phone"), {"context": plugin.PHONE_NOTE})

    def test_a_profile_bot_reads_the_same_folder_the_bridge_writes(self):
        root = self.home
        bot = root / "profiles" / "bot"
        bot.mkdir(parents=True)
        real = load_plugin()  # unpatched _marker_dirs
        with patch.dict(os.environ, {}):
            os.environ.pop("HM_PHONE_TURNS_DIR", None)
            self.assertIsNone(phone.marker_dir(bot))  # no config.yaml: not a Hermes home, nothing written
            (root / "config.yaml").write_text("{}\n")
            with patch.object(real, "_hermes_home", lambda: bot):
                self.assertIn(phone.marker_dir(bot), real._marker_dirs())
            self.assertEqual(phone.marker_dir(bot), root / "mobile" / "phone-turns")


class Gateway:
    """The session protocol as the turn engine drives it, recording which phone markers existed at each call."""

    def __init__(self, frames=(), submit=None, status="started"):
        self.frames, self.submit, self.status = list(frames), submit, status
        self.calls = []
        self.at_submit = None

    @asynccontextmanager
    async def connect(self, _home):
        self.events = asyncio.Queue()
        for f in self.frames:
            self.events.put_nowait(f)
        yield self

    async def rpc(self, client, method, **params):
        self.calls.append((method, params))
        if method == "session.resume":
            return {"session_id": "canon", "stored_session_id": "stored", "execution_generation": 1, "pending": []}
        if method == "prompt.submit":
            self.at_submit = plugin.live_sessions()
            if self.submit:
                raise self.submit
            return {"admission_id": "adm-%d" % len(self.calls), "status": self.status, "execution_generation": 3}
        if method in ("session.interrupt", "prompt.cancel"):
            return {"status": "terminal"}
        raise AssertionError("unexpected %s" % method)


def event(kind, **payload):
    return {"method": "event", "params": {"type": kind, "payload": payload}}


class BridgeMarkerTests(unittest.TestCase):
    def setUp(self):
        self.dir = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.dict(os.environ, {"HM_PHONE_TURNS_DIR": str(self.dir)}))
        self.enterContext(patch.object(plugin, "_marker_dirs", lambda: [self.dir]))
        self.enterContext(patch.object(plugin, "_hermes_home", lambda: self.home))
        self.enterContext(patch.dict(engine.TURNS, clear=True))
        self.enterContext(patch.object(phone, "DEVICE_NAME", lambda did: {"dev1": "Zayd's iPhone"}.get(did)))

    def drive(self, gateway, turn):
        with patch.object(engine, "connect", gateway.connect), patch.object(engine, "_rpc", gateway.rpc):
            asyncio.run(engine._drive(turn))

    def turn(self):
        turn = engine.Turn("default", self.home, "chat", "hello", {})
        turn.device_id = "dev1"
        return turn

    def files(self):
        return sorted(p.name for p in self.dir.glob("*.json"))

    def test_marked_before_submit_under_every_id_and_removed_on_completion(self):
        gateway = Gateway([event("message.complete", outcome="completed", content="done")])
        turn = self.turn()
        self.drive(gateway, turn)
        self.assertEqual(gateway.at_submit, {"chat", "canon", "stored"})
        self.assertEqual(turn._terminal["event"], "run.completed")
        self.assertEqual(self.files(), [])
        self.assertIsNone(hook("canon"))

    def test_the_marker_names_the_phone_and_is_private(self):
        seen = {}

        class Peek(Gateway):
            async def rpc(inner, client, method, **params):
                if method == "prompt.submit":
                    path = next(self.dir.glob("stored.*.json"))
                    seen["data"] = json.loads(path.read_text())
                    seen["mode"] = path.stat().st_mode & 0o777
                return await Gateway.rpc(inner, client, method, **params)

        self.drive(Peek([event("message.complete", outcome="completed")]), self.turn())
        self.assertEqual(seen["data"]["device"], "Zayd's iPhone")
        self.assertEqual(seen["data"]["session_id"], "stored")
        self.assertAlmostEqual(seen["data"]["expires"] - seen["data"]["created"], phone.TTL, delta=1)
        if os.name == "posix":
            self.assertEqual(seen["mode"], 0o600)

    def test_removed_when_the_turn_fails(self):
        turn = self.turn()
        self.drive(Gateway([event("error", message="provider exploded")]), turn)
        self.assertEqual(turn._terminal["event"], "run.failed")
        self.assertEqual(self.files(), [])

    def test_removed_when_the_submit_is_refused(self):
        gateway = Gateway(submit=engine.TurnError("Hermes refused this request. (prompt.submit: invalid_params)"))
        turn = self.turn()
        self.drive(gateway, turn)
        self.assertEqual(gateway.at_submit, {"chat", "canon", "stored"})
        self.assertEqual(turn._terminal["event"], "run.failed")
        self.assertEqual(self.files(), [])

    def test_removed_when_the_phone_stops_the_turn(self):
        turn = self.turn()
        phone.mark(turn, "chat", "canon")
        self.assertEqual(plugin.live_sessions(), {"chat", "canon"})
        gateway = Gateway()
        turn.admission, turn.generation, turn.client = "adm", 3, gateway
        with patch.object(engine, "connect", gateway.connect), patch.object(engine, "_rpc", gateway.rpc):
            engine.stop(turn)
        self.assertIn("session.interrupt", [m for m, _ in gateway.calls])
        self.assertEqual(self.files(), [])

    def test_a_queued_message_keeps_its_own_marker_until_its_own_turn_ends(self):
        first = self.turn()
        first.client, first.generation, first.canonical_sid = None, 3, "canon"
        phone.mark(first, "chat", "canon")
        gateway = Gateway(status="queued")
        first.client = gateway
        submission = uuid.uuid4().hex
        with patch.object(engine, "connect", gateway.connect), patch.object(engine, "_rpc", gateway.rpc), \
                patch.object(engine, "_drive", lambda t: asyncio.sleep(0)):
            out = asyncio.run(engine._follow_up(first, "queue", "and then this", submission))
        self.assertEqual(out["status"], "queued")
        queued = engine.TURNS[out["turn_id"]]
        self.assertEqual(queued.phone_key, "q_" + submission)
        self.assertEqual(sorted(p.name for p in queued.phone_marks),
                         ["canon.q_%s.json" % submission, "chat.q_%s.json" % submission])
        phone.clear(first)  # the reply ahead of it ends
        self.assertEqual(plugin.live_sessions(), {"chat", "canon"})  # the queued message is still a phone turn
        self.drive(Gateway([event("message.complete", outcome="completed", admission_id=queued.admission)]), queued)
        self.assertEqual(self.files(), [])

    def test_a_refused_queued_message_leaves_no_marker(self):
        first = self.turn()
        first.generation, first.canonical_sid = 3, "canon"
        gateway = Gateway(submit=engine.TurnError("queue_full"))
        first.client = gateway
        with patch.object(engine, "connect", gateway.connect), patch.object(engine, "_rpc", gateway.rpc):
            with self.assertRaises(engine.TurnError):
                asyncio.run(engine._follow_up(first, "queue", "one more", uuid.uuid4().hex))
        self.assertEqual(gateway.at_submit, {"chat", "canon"})
        self.assertEqual(self.files(), [])

    def test_cancelling_a_queued_message_removes_its_marker(self):
        queued = self.turn()
        queued.admission = "adm-q"
        phone.mark(queued, "chat")
        engine.TURNS[queued.id] = queued

        class Pending(Gateway):
            async def rpc(inner, client, method, **params):
                if method == "session.resume":
                    return {"session_id": "chat", "pending": [{"admission_id": "adm-q", "status": "queued"}]}
                return await Gateway.rpc(inner, client, method, **params)

        gateway = Pending()
        with patch.object(engine, "connect", gateway.connect), patch.object(engine, "_rpc", gateway.rpc):
            asyncio.run(engine._queue_action(self.home, "default", "chat", "adm-q", "cancel"))
        self.assertTrue(queued.retired)
        self.assertEqual(self.files(), [])

    def test_a_waiting_turn_refreshes_and_expired_leftovers_are_pruned(self):
        old = write_marker(self.dir, "ghost", key="turn_dead", created=time.time() - 7200, expires=time.time() - 3600)
        turn = self.turn()
        phone.mark(turn, "chat")
        self.assertFalse(old.exists())  # a bridge that died mid-turn left it
        path = next(self.dir.glob("chat.*.json"))
        before = json.loads(path.read_text())["expires"]
        time.sleep(0.01)
        phone.refresh(turn)
        self.assertGreater(json.loads(path.read_text())["expires"], before)
        phone.clear(turn)
        phone.refresh(turn)  # nothing to refresh once cleared: never brought back
        self.assertEqual(self.files(), [])

    def test_never_raises_and_skips_unsafe_ids(self):
        turn = self.turn()
        phone.mark(turn, "../../etc/passwd", "a/b", "", None, "chat")
        self.assertEqual(self.files(), ["chat.%s.json" % turn.id])
        blocked = self.dir / "blocked"
        blocked.write_text("a file where the folder should be")
        with patch.dict(os.environ, {"HM_PHONE_TURNS_DIR": str(blocked)}):
            other = self.turn()
            phone.mark(other, "chat")  # can't write: no exception, no note
            phone.clear(other)
        phone.clear(SimpleNamespace())


def fake_hermes(bin_dir, log):
    """A `hermes` that records each call and enables the plugin the way Hermes writes config.yaml."""
    script = bin_dir / "hermes"
    script.write_text("#!%s\nimport os, sys, yaml\nfrom pathlib import Path\n"
                      "open(%r, 'a').write(' '.join(sys.argv[1:]) + ' @ ' + os.environ['HERMES_HOME'] + '\\n')\n"
                      "cfg = Path(os.environ['HERMES_HOME']) / 'config.yaml'\n"
                      "data = (yaml.safe_load(cfg.read_text()) if cfg.exists() else None) or {}\n"
                      "data.setdefault('plugins', {}).setdefault('enabled', []).append(sys.argv[3])\n"
                      "cfg.write_text(yaml.safe_dump(data))\n" % (sys.executable, str(log)))
    script.chmod(0o755)


@unittest.skipIf(os.name == "nt", "POSIX shims")
class InstallTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.home = self.root / ".hermes"
        (self.home / "profiles" / "bot").mkdir(parents=True)
        (self.home / "config.yaml").write_text("model: {}\n")
        (self.home / "profiles" / "bot" / "config.yaml").write_text("plugins:\n  disabled: []\n")
        (self.home / "profiles" / "gone").mkdir()  # no identity marker: not a bot
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.log = self.root / "calls.log"
        fake_hermes(self.bin, self.log)
        self.enterContext(patch.dict(os.environ, {"PATH": "%s:/usr/bin:/bin" % self.bin}))
        os.environ.pop("HERMES_BIN", None)

    def calls(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def test_copies_and_enables_for_every_bot_then_is_idempotent(self):
        out = []
        self.assertEqual(phone.install(self.home, out=out.append), 0)
        for home in (self.home, self.home / "profiles" / "bot"):
            self.assertEqual(phone.installed_state(home), "current")
            self.assertTrue(phone.enabled(home))
        self.assertFalse((self.home / "profiles" / "gone" / "plugins").exists())
        self.assertEqual(self.calls(), ["plugins enable prometheus-phone @ %s" % self.home,
                                        "plugins enable prometheus-phone @ %s" % (self.home / "profiles" / "bot")])
        self.assertEqual(phone.doctor_check(self.home)[0], "ok")
        # Again: nothing copied, Hermes not asked again.
        out = []
        self.assertEqual(phone.install(self.home, out=out.append), 0)
        self.assertEqual(len(self.calls()), 2)
        self.assertTrue(all("already enabled" in line for line in out), out)

    def test_an_updated_plugin_is_copied_over_the_old_one(self):
        phone.install(self.home, out=lambda _: None)
        installed = self.home / "plugins" / phone.PLUGIN_NAME / "__init__.py"
        installed.write_text("# an older version\n")
        self.assertEqual(phone.doctor_check(self.home)[0], "warn")
        out = []
        phone.install(self.home, out=out.append)
        self.assertEqual(installed.read_bytes(), (PLUGIN_DIR / "__init__.py").read_bytes())
        self.assertTrue(any("updated" in line for line in out), out)
        self.assertTrue(any("gateway restarts" in line for line in out), out)

    def test_without_hermes_it_copies_and_says_how_to_enable(self):
        os.environ["PATH"] = "/usr/bin:/bin"
        out = []
        self.assertEqual(phone.install(self.home, out=out.append), 2)
        self.assertEqual(phone.installed_state(self.home), "current")
        self.assertFalse(phone.enabled(self.home))
        self.assertTrue(any("hermes plugins enable prometheus-phone" in line for line in out), out)

    def test_a_disabled_plugin_counts_as_off(self):
        phone.install(self.home, out=lambda _: None)
        (self.home / "config.yaml").write_text("plugins:\n  enabled: [prometheus-phone]\n  disabled: [prometheus-phone]\n")
        self.assertFalse(phone.enabled(self.home))


class DoctorTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (self.home / "config.yaml").write_text("{}\n")

    def check(self):
        return phone.doctor_check(self.home, lambda: ["default"], lambda pid: self.home)

    def test_missing_then_disabled_then_stale_then_ok(self):
        status, detail, fix = self.check()
        self.assertEqual(status, "warn")
        self.assertIn("default: not installed", detail)
        self.assertIn("install", fix)
        self.assertIn("hermes plugins enable prometheus-phone", fix)
        phone.copy_plugin(self.home)
        self.assertIn("not enabled", self.check()[1])
        (self.home / "config.yaml").write_text("plugins:\n  enabled: [prometheus-phone]\n")
        self.assertEqual(self.check(), ("ok", self.check()[1], ""))
        (self.home / "plugins" / phone.PLUGIN_NAME / "plugin.yaml").write_text("name: prometheus-phone\nversion: 0\n")
        self.assertIn("an older copy", self.check()[1])

    def test_the_doctor_runs_it(self):
        import bridge_doctor
        results = []
        with patch.object(bridge_doctor, "_check", lambda r, *a: results.append(a)):
            try:
                bridge_doctor.run(self.home, 1, lambda: ["default"], lambda pid: self.home)
            except Exception:
                pass
        self.assertIn("phone-note", [a[0] for a in results])


def _hermes_cli_importable():
    try:
        r = subprocess.run([sys.executable, "-c", "import hermes_cli.plugins_cmd, hermes_cli.lifecycle"],
                           capture_output=True, timeout=60, cwd=tempfile.gettempdir())
        return r.returncode == 0
    except Exception:
        return False


PROBE = """
import json, sys
from hermes_cli import plugins as P
P.discover_plugins(force=True)
from hermes_cli.lifecycle import invoke_hook
out = {}
for sid in sys.argv[1:]:
    out[sid] = invoke_hook("pre_llm_call", session_id=sid, task_id="t", turn_id="u", user_message="hi",
                           conversation_history=[], is_first_turn=True, model="m", platform="gui",
                           parent_session_id="", sender_id="")
print(json.dumps(out))
"""


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("plutil"), "needs macOS plutil (install.sh's sandbox)")
@unittest.skipUnless(_hermes_cli_importable(), "needs Hermes's own Python (source Bridge/hermes-python.sh)")
class RealHermesTests(unittest.TestCase):
    """install.sh in a sandbox, enabling through Hermes's real `hermes plugins enable`, then Hermes's real plugin
    loader calling the hook. Slow (Hermes prepares a runtime for the sandbox home), so one test covers the chain."""

    def test_install_enables_and_hermes_loads_the_hook(self):
        from test_install_env import Sandbox
        box = Sandbox("run_install")
        box.OS = "Darwin"
        box.setUp()
        self.addCleanup(box.doCleanups)
        hermes = box.shims / "hermes"
        hermes.write_text('#!/bin/sh\nexec "%s" -m hermes_cli.main "$@"\n' % sys.executable)
        hermes.chmod(0o755)
        home = box.home / ".hermes"
        home.mkdir()
        (home / "config.yaml").write_text("model: {}\n")
        r = box.run_install()  # a fresh environment: no marker-folder override reaches it
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("Phone note plugin (main home): copied, enabled.", r.stdout)
        self.assertEqual(phone.installed_state(home), "current")
        self.assertTrue(phone.enabled(home))
        self.assertTrue(str(home).startswith(str(box.root)))  # never the real Hermes home

        # The bridge marks a turn; Hermes's own loader runs the hook from the installed copy.
        with patch.dict(os.environ, {}):
            os.environ.pop("HM_PHONE_TURNS_DIR", None)
            turn = SimpleNamespace(home=home, id="turn_" + uuid.uuid4().hex, device_id=None)
            phone.mark(turn, "20261129_120000_phone1")
        self.assertTrue(any((home / "mobile" / "phone-turns").glob("*.json")))
        env = {"HOME": str(box.home), "HERMES_HOME": str(home), "PATH": "/usr/bin:/bin", "TMPDIR": str(box.root)}
        probe = subprocess.run([sys.executable, "-c", PROBE, "20261129_120000_phone1", "20261129_120000_desk01"],
                               env=env, capture_output=True, text=True, timeout=120, cwd=str(box.root))
        self.assertEqual(probe.returncode, 0, probe.stderr[-2000:])
        got = json.loads(probe.stdout.strip().splitlines()[-1])
        self.assertEqual(got["20261129_120000_phone1"], [{"context": plugin.PHONE_NOTE}])
        self.assertEqual(got["20261129_120000_desk01"], [])
        phone.clear(turn)
        probe = subprocess.run([sys.executable, "-c", PROBE, "20261129_120000_phone1"],
                               env=env, capture_output=True, text=True, timeout=120, cwd=str(box.root))
        self.assertEqual(json.loads(probe.stdout.strip().splitlines()[-1])["20261129_120000_phone1"], [])


if __name__ == "__main__":
    unittest.main()
