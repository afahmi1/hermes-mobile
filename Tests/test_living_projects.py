"""Build 59: living projects. Rules stored apart from instructions and sent with project context, useful files
(tool-call writes, repo docs, vault notes) with secrets and private folders kept out, projects that grow from the
chats he comes back with while his own edits stay his, near-duplicate topics linked instead of doubled, and the
multi-day look back on the first pass.

The LLM is always a fake (no test talks to Hermes). Every path lives in a temp dir outside the checkout; the real
~/.hermes/mobile is never touched (_isolation.py is imported first, and each test asserts it never wrote there).
"""
import _isolation  # noqa: F401  (must precede any bridge import)
import json
import os
import sqlite3
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_autoprojects as ap  # noqa: E402
import bridge_manage  # noqa: E402
import bridge_workspaces  # noqa: E402
import install_env  # noqa: E402

DAY = 86400
CHECKOUT = Path(__file__).resolve().parents[1]


def _db(path):
    con = sqlite3.connect(path)
    con.executescript("""
    CREATE TABLE sessions(id TEXT PRIMARY KEY, title TEXT, source TEXT DEFAULT 'gui', started_at REAL,
      last_activity_at REAL, parent_session_id TEXT, end_reason TEXT, cwd TEXT, message_count INTEGER DEFAULT 4,
      hidden INTEGER DEFAULT 0, archived INTEGER DEFAULT 0);
    CREATE TABLE messages(id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT, tool_calls TEXT,
      timestamp REAL);
    """)
    return con


def _calls(*pairs):
    return json.dumps([{"id": "c%d" % i, "type": "function",
                        "function": {"name": name, "arguments": json.dumps(args)}} for i, (name, args) in enumerate(pairs)])


def _chat(con, sid, title, text, ago, now, wrote=(), workdir=None, cwd=None, reply="Done."):
    """A chat with one user message per `ago` day (days before now), and one assistant turn whose tool calls
    write `wrote` (and run a terminal in `workdir`)."""
    con.execute("INSERT INTO sessions(id,title,source,started_at,last_activity_at,cwd) VALUES(?,?,?,?,?,?)",
                (sid, title, "gui", now - 40 * DAY, now - min(ago) * DAY, cwd))
    for i, a in enumerate(sorted(ago, reverse=True)):
        con.execute("INSERT INTO messages(session_id,role,content,timestamp) VALUES(?,?,?,?)",
                    (sid, "user", text, now - a * DAY + i))
    pairs = [("write_file", {"path": p, "content": "x"}) for p in wrote]
    if workdir:
        pairs.append(("terminal", {"command": "make test", "workdir": workdir}))
    if pairs:
        con.execute("INSERT INTO messages(session_id,role,content,tool_calls,timestamp) VALUES(?,?,?,?,?)",
                    (sid, "assistant", "", _calls(*pairs), now - min(ago) * DAY + 30))
    con.execute("INSERT INTO messages(session_id,role,content,timestamp) VALUES(?,?,?,?)",
                (sid, "assistant", reply, now - min(ago) * DAY + 60))
    con.commit()


def _draft(n, title="Grip rig", summary="A test rig for finger grip.", rules="- Never push to main.\n- Always run the tests.",
           instructions="- Work in the rig repo.\n- Keep notes short.", context="## What was built\n- The rig.",
           files=(), is_project=True, existing="", chats=None):
    return json.dumps({"is_project": is_project, "reason": "same work", "existing": existing, "title": title,
                       "summary": summary, "rules": rules, "instructions": instructions, "context": context,
                       "files": list(files), "chats": chats if chats is not None else list(range(1, n + 1))})


class LivingEnv:
    """The parts of the live bridge that bridge_autoprojects needs, under test control."""

    lock = threading.Lock()

    def __init__(self, root, profiles=("default",)):
        self.root = Path(root)
        self.state = self.root / "state"
        self.state.mkdir()
        self.db = self.root / "state.db"
        self._profiles = list(profiles)
        self._projects = []
        self.replies, self.prompts, self.logs = [], [], []
        self.now_value = time.time()
        self.excluded = [str(self.root / "bridge-state")]
        self.vaults = []
        self._m = bridge_manage.Manage(self.state)
        self._s = bridge_workspaces.WorkspaceStore(self.state / "workspaces")
        self._s.seed_assignments({})

    def now(self):
        return self.now_value

    def profiles(self):
        return self._profiles

    def ro(self, pid):
        con = sqlite3.connect(self.db.resolve().as_uri() + "?mode=ro", uri=True)
        con.row_factory = sqlite3.Row
        return con

    def manage(self):
        return self._m

    def store(self):
        return self._s

    def projects(self):
        return list(self._projects)

    def catalog_ids(self):
        return {p["id"] for p in self.projects()}

    def eligible(self, project):
        return ["default"]

    def owned(self, pid, cwd):
        return False

    def bodies(self, pid, sid):
        con = self.ro(pid)
        try:
            return [(r["role"], r["content"] or "") for r in
                    con.execute("SELECT role, content FROM messages WHERE session_id=? ORDER BY id", (sid,))]
        finally:
            con.close()

    def llm(self, profile, system, user):
        self.prompts.append(user)
        return self.replies.pop(0) if self.replies else None

    def log(self, message):
        self.logs.append(message)

    def file_roots(self):
        return [str(self.root)]

    def excluded_roots(self):
        return self.excluded

    def vault_roots(self):
        return self.vaults


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="hm59-living-")).resolve()
        self.addCleanup(__import__("shutil").rmtree, self.tmp, True)
        self.assertFalse(str(self.tmp).startswith(str(CHECKOUT) + "/"), "temp dirs live outside the checkout")
        self.assertFalse(_isolation.inside_real_state(self.tmp))
        self.env = LivingEnv(self.tmp)
        self.con = _db(self.env.db)
        self.addCleanup(self.con.close)
        self.addCleanup(self.env.store().close)
        self.now = self.env.now_value
        # A repo the chats work in, with its key docs, and one secret next to them.
        self.repo = self.tmp / "code" / "grip-rig"
        (self.repo / ".git").mkdir(parents=True)
        (self.repo / "src").mkdir()
        (self.repo / "README.md").write_text("# Grip rig\nMeasures finger grip.\n")
        (self.repo / "AGENTS.md").write_text("# Agents\nRun make test before pushing.\n")
        (self.repo / "DESIGN.md").write_text("# Design\nLoad cell, 3D-printed fingers.\n")
        (self.repo / "src" / "rig.py").write_text("print('grip')\n")
        (self.repo / "src" / "notes.md").write_text("Calibrate the load cell weekly.\n")
        (self.repo / ".env").write_text("API_KEY=abcdefgh12345678\n")
        (self.repo / "src" / "settings.py").write_text("OPENAI_API_KEY = 'sk-proj-abcdefghijklmnopqrstuvwxyz123456'\n")
        (self.repo / "src" / "deploy.pem").write_text("-----BEGIN RSA PRIVATE KEY-----\nxyz\n")

    def seed_rig(self, n=3, ago_sets=((9, 8), (5,), (2,)), titles=("Grip rig load cell", "Grip rig fingers", "Grip rig calibration")):
        for i in range(n):
            _chat(self.con, "s%d" % (i + 1), titles[i % len(titles)], "Work on the grip rig load cell", ago_sets[i % len(ago_sets)],
                  self.now, wrote=[str(self.repo / "src" / "rig.py"), str(self.repo / "src" / "notes.md")],
                  workdir=str(self.repo))

    def make(self):
        """A spotted project from the seeded chats, the way the background pass makes it."""
        self.env.replies = [_draft(3)]
        report = ap.detect(self.env, force=True)
        self.assertEqual(len(report["created"]), 1, report)
        return report["created"][0]["project_id"]


class RulesStorageTest(Base):
    def test_rules_are_stored_apart_from_instructions_and_ride_with_project_context(self):
        s = self.env.store()
        s.save_instructions("p1", "- Work in the repo.")
        rev = s.save_rules("p1", "- Never push to main.")
        self.assertEqual(s.detail("p1")["rules"], "- Never push to main.")
        self.assertEqual(s.detail("p1")["instructions"], "- Work in the repo.")
        text, summary = s.context("p1")
        self.assertEqual(summary, {"instructions": True, "rules": True, "files": []})
        doc = json.loads(text[text.index("{"):text.rindex("}") + 1])
        self.assertEqual(doc["rules"], "- Never push to main.")
        self.assertEqual(doc["instructions"], "- Work in the repo.")
        self.assertIn("hard constraints", text)
        # Compare-and-swap like instructions, and the same 4096-byte cap.
        with self.assertRaises(bridge_workspaces.WorkspaceError) as e:
            s.save_rules("p1", "- Other.", "0" * 64)
        self.assertEqual(e.exception.kind, "stale")
        s.save_rules("p1", "- Always test.", rev)
        with self.assertRaises(bridge_workspaces.WorkspaceError) as e:
            s.save_rules("p1", "x" * 4097)
        self.assertEqual(e.exception.code, 413)
        # Rules alone still make a context, and count toward the projects holding data.
        s.save_rules("p2", "- Only on weekdays.")
        self.assertEqual(s.context("p2")[1], {"instructions": False, "rules": True, "files": []})
        s.save_rules("p2", "")
        self.assertEqual(s.context("p2"), ("", {"instructions": False, "rules": False, "files": []}))

    def test_parse_draft_keeps_rules_out_of_instructions(self):
        text = _draft(1, rules="- Never push to main.\nAlways run the tests.",
                      instructions="- Never push to main.\n- Work in the repo.")
        d = ap.parse_draft(text, 1, [])
        self.assertEqual(d["rules"].splitlines(), ["- Never push to main.", "- Always run the tests."])
        self.assertEqual(d["instructions"], "- Work in the repo.")
        # A reply without the field (an older model or route) still parses.
        old = json.loads(_draft(1))
        old.pop("rules")
        self.assertEqual(ap.parse_draft(json.dumps(old), 1, [])["rules"], "")

    def test_rule_hints_find_rules_said_mid_chat(self):
        bodies = [[("user", "Let's start the rig."), ("assistant", "ok"), ("user", "Never touch the main branch. Thanks.")]]
        self.assertEqual(ap.rule_hints(bodies), ["Never touch the main branch."])


class FilesTest(Base):
    def test_files_come_from_writes_repo_docs_and_vault_without_secrets(self):
        vault = self.tmp / "vault"
        (vault / ".obsidian").mkdir(parents=True)
        (vault / "topics").mkdir()
        (vault / "daily").mkdir()
        (vault / "health").mkdir()
        (vault / "topics" / "grip-rig.md").write_text("# Grip rig\nload cell, fingers, calibration\n")
        (vault / "topics" / "trading-desk.md").write_text("grip rig load cell fingers calibration\n")
        (vault / "daily" / "2026-11-20.md").write_text("grip rig load cell fingers calibration\n")
        (vault / "health" / "grip.md").write_text("grip rig load cell fingers calibration\n")
        (vault / "processes").mkdir()
        (vault / "processes" / "grip-rig-desk.md").write_text(
            "grip rig load cell\nTrading lab: the trades, the portfolio and the options it picked tonight.\n")
        daily = self.tmp / "notes" / "daily"
        daily.mkdir(parents=True)
        (daily / "2026-11-19.md").write_text("grip rig notes for the day\n")
        self.env.vaults = [str(vault)]
        journal = self.tmp / "CaptainsLog"
        journal.mkdir()
        (journal / "rig.md").write_text("private\n")
        excluded = self.tmp / "bridge-state"
        excluded.mkdir()
        (excluded / "bridge.log").write_text("token log\n")
        _chat(self.con, "s1", "Grip rig", "grip rig load cell", (3,), self.now,
              wrote=[str(self.repo / "src" / "rig.py"), str(self.repo / ".env"), str(self.repo / "src" / "settings.py"),
                     str(self.repo / "src" / "deploy.pem"), str(journal / "rig.md"), str(excluded / "bridge.log")],
              workdir=str(self.repo),
              reply="Saved %s and %s, see %s" % (self.repo / "src" / "notes.md", journal / "rig.md", daily / "2026-11-19.md"))
        chats = ap.list_chats(self.env.ro("default"), "default", self.now - 30 * DAY)
        ap.add_activity(self.env, self.env.ro("default"), chats, ap._roots(self.env))
        self.assertEqual(set(chats[0].roots), {str(self.repo)})
        self.assertIn("@grip-rig", chats[0].terms)
        files = ap.gather_files(self.env, chats, ap._bodies(self.env, chats), {"grip", "rig", "load", "cell"})
        got = {(os.path.basename(f.path), f.why) for f in files}
        self.assertIn(("rig.py", "wrote"), got)
        self.assertTrue({("README.md", "repo"), ("AGENTS.md", "repo"), ("DESIGN.md", "repo")} <= got)
        self.assertIn(("notes.md", "named"), got)
        self.assertIn(("grip-rig.md", "vault"), got)
        names = {os.path.basename(f.path) for f in files}
        for bad in (".env", "settings.py", "deploy.pem", "rig.md", "bridge.log", "trading-desk.md", "2026-11-20.md",
                    "grip-rig-desk.md", "2026-11-19.md"):
            self.assertNotIn(bad, names, bad)
        self.assertFalse(any("/health/" in f.path for f in files))

    def test_worktree_resolves_to_its_main_repo(self):
        wt = self.tmp / "scratch" / "wt1"
        wt.mkdir(parents=True)
        (wt / ".git").write_text("gitdir: %s/.git/worktrees/wt1\n" % self.repo)
        roots = ap._roots(self.env)
        self.assertEqual(roots.of(str(wt / "src" / "x.py")), str(self.repo))
        self.assertIsNone(roots.of(str(self.tmp / "loose" / "x.py")))  # no repo above: no project folder

    def test_private_paths(self):
        for p in ("/u/CaptainsLog/a.md", "/u/.hermes/profiles/bacta-protocol/x.md", "/u/robinhood-cli/x.py",
                  "/u/notes/journal/x.md"):
            self.assertTrue(ap.private_path(p), p)
        self.assertFalse(ap.private_path("/u/code/grip-rig/README.md"))
        self.assertTrue(ap.private_path("/u/v/topics/agentic-trading-strategy.md", leaf=True))

    def test_new_project_gets_context_md_rules_and_files(self):
        self.seed_rig()
        pid = self.make()
        d = self.env.store().detail(pid)
        self.assertEqual(d["rules"], "- Never push to main.\n- Always run the tests.")
        self.assertTrue(d["instructions"].startswith("- Work in the rig repo."))
        names = [f["name"] for f in d["files"]]
        self.assertEqual(names[0], ap.CONTEXT_NAME)
        self.assertLessEqual(len(names), bridge_workspaces.MAX_FILES)
        self.assertTrue({"AGENTS.md", "DESIGN.md"} & set(names), names)
        ctx = self.env.store().get_file(pid, self.env.store().file_named(pid, ap.CONTEXT_NAME)[0])["content"]
        for section in ("# Grip rig", "## What was built", "## Key paths", "## Chats"):
            self.assertIn(section, ctx)
        self.assertIn("grip-rig (repo)", ctx)
        arts = {a["name"] for a in d["artifacts"]}
        self.assertIn("rig.py", arts)
        self.assertNotIn(".env", arts | set(names))

    def test_context_md_always_fits_the_file_cap(self):
        self.seed_rig()
        self.env.replies = [_draft(3, context="## What was built\n" + "\n".join("- item %d %s" % (i, "x" * 80) for i in range(400)))]
        pid = ap.detect(self.env, force=True)["created"][0]["project_id"]
        f = [x for x in self.env.store().files_with_sha(pid) if x["name"] == ap.CONTEXT_NAME][0]
        self.assertLessEqual(f["size"], ap.CONTEXT_FILE_BYTES)
        # Even with no context from the model at all, Context.md is written.
        self.assertIn("# T", ap.compose_context({"title": "T", "summary": "", "context": ""}, [], []))


class GrowthTest(Base):
    def test_new_chat_on_the_same_work_links_and_refreshes_and_hand_edits_stay(self):
        self.seed_rig()
        pid = self.make()
        store, m = self.env.store(), self.env.manage()
        # He edits the instructions by hand; Hermes wrote the rules and Context.md.
        store.save_instructions(pid, "- My own way of working.")
        # Days later he comes back to the same work in a new chat (same repo, same words).
        _chat(self.con, "s9", "Grip rig sensor swap", "Swap the grip rig load cell sensor", (0,), self.now,
              wrote=[str(self.repo / "src" / "rig.py")], workdir=str(self.repo))
        self.env.now_value += 6 * 3600
        self.env.replies = [_draft(1, rules="- Never push to main.\n- Always run the tests.\n- Never change the load cell wiring.",
                                   instructions="- Work in the rig repo.\n- Log every calibration.",
                                   context="## What was built\n- The rig.\n- A new sensor mount.", chats=[1])]
        report = ap.detect(self.env)
        self.assertEqual([g["project_id"] for g in report["grown"]], [pid], report)
        self.assertEqual(store.project_for("default", "s9"), pid)
        d = store.detail(pid)
        self.assertIn("Never change the load cell wiring", d["rules"])     # Hermes's: replaced
        self.assertEqual(d["instructions"], "- My own way of working.")   # his: untouched
        ctx = store.get_file(pid, store.file_named(pid, ap.CONTEXT_NAME)[0])["content"]
        self.assertIn("A new sensor mount", ctx)
        self.assertIn("Instruction to consider: Log every calibration.", ctx)
        mark = m.growth_marks()[pid]
        self.assertGreaterEqual(mark["chats"], 1)
        self.assertIn("rules", mark["fields"])
        # Now he edits Context.md too: the next refresh appends a dated suggestion, never replaces it.
        have = store.file_named(pid, ap.CONTEXT_NAME)
        store.put_file(pid, have[0], "# My notes\n- keep this\n", have[1])
        _chat(self.con, "s10", "Grip rig enclosure", "Print the grip rig enclosure", (0,), self.now + 1,
              wrote=[str(self.repo / "src" / "rig.py")], workdir=str(self.repo))
        self.env.now_value += 6 * 3600
        self.env.replies = [_draft(1, context="## Current state\n- Enclosure printed.", chats=[1])]
        ap.detect(self.env)
        ctx = store.get_file(pid, store.file_named(pid, ap.CONTEXT_NAME)[0])["content"]
        self.assertTrue(ctx.startswith("# My notes\n- keep this\n"))
        self.assertIn("## Hermes suggests (%s)" % time.strftime("%Y-%m-%d", time.localtime(self.env.now_value)), ctx)
        self.assertIn("Enclosure printed.", ctx)

    def test_a_project_he_made_only_gets_chats_linked(self):
        m, store = self.env.manage(), self.env.store()
        made = m.create_project("Grip rig", "My rig.", None, set())
        self.env._projects = [made]
        store.save_instructions(made["id"], "- Mine.")
        _chat(self.con, "s1", "Grip rig wiring", "grip rig wiring", (3,), self.now)
        _chat(self.con, "s2", "Grip rig housing", "grip rig housing", (1,), self.now,
              wrote=[str(self.repo / "src" / "rig.py")], workdir=str(self.repo))
        report = ap.detect(self.env, force=True)
        self.assertEqual(store.project_for("default", "s1"), made["id"])  # "grip rig" in the title: plainly his
        self.assertEqual(store.project_for("default", "s2"), made["id"])
        d = store.detail(made["id"])
        self.assertEqual((d["instructions"], d["rules"], d["files"], d["artifacts"]), ("- Mine.", "", [], []))
        self.assertIsNone(m.meta(made["id"]))  # still his, not "Made by Hermes"
        self.assertEqual(self.env.prompts, [])  # plain matches need no model call
        self.assertIn(made["id"], m.growth_marks())
        self.assertEqual(report["created"], [])

    def test_a_chat_he_took_out_is_never_linked_again(self):
        m, store = self.env.manage(), self.env.store()
        made = m.create_project("Grip rig", None, None, set())
        self.env._projects = [made]
        _chat(self.con, "s1", "Grip rig wiring", "grip rig wiring", (3,), self.now)
        ap.detect(self.env, force=True)
        self.assertTrue(store.unlink_chat(made["id"], "default", "s1"))
        m.add_unlinked(made["id"], ("default", "s1"))
        ap.detect(self.env, force=True)
        self.assertIsNone(store.project_for("default", "s1"))

    def test_quick_link_after_a_reply_needs_no_model(self):
        self.seed_rig()
        pid = self.make()
        _chat(self.con, "s9", "Grip rig sensor swap", "Swap the grip rig load cell", (0,), self.now,
              wrote=[str(self.repo / "src" / "rig.py")], workdir=str(self.repo))
        before = len(self.env.prompts)
        self.assertEqual(ap.quick_link(self.env, "default", "s9"), pid)
        self.assertEqual(len(self.env.prompts), before)
        self.assertEqual(self.env.store().project_for("default", "s9"), pid)
        self.assertIn(("default", "s9"), self.env.manage().growth(pid)["pending"])
        self.assertIsNone(ap.quick_link(self.env, "default", "s9"))  # already linked: nothing to do
        # An unrelated chat stays out.
        _chat(self.con, "s20", "Pasta recipe", "how long to boil penne", (0,), self.now)
        self.assertIsNone(ap.quick_link(self.env, "default", "s20"))


class NearDuplicateTest(Base):
    def test_near_duplicate_title(self):
        projects = [{"id": "cron-fleet-health", "title": "Cron fleet health"}, {"id": "birds", "title": "Local birds"}]
        self.assertEqual(ap.near_duplicate("Cron fleet reliability", projects), "cron-fleet-health")
        self.assertEqual(ap.near_duplicate("Birds", projects), "birds")
        self.assertIsNone(ap.near_duplicate("Grip rig", projects))

    def test_a_near_duplicate_topic_grows_the_project_instead_of_making_a_second(self):
        m, store = self.env.manage(), self.env.store()
        made = m.create_project("Cron fleet health", "Keep cron jobs healthy.", None, set())
        m.save_meta(made["id"], "spotted", "kept", ["cron"], [], {}, 1)
        # Three new chats over two days, about the same jobs in other words.
        for i, ago in enumerate((4, 4, 1)):
            _chat(self.con, "r%d" % i, "Scheduler retries %d" % i, "scheduler retries keep failing", (ago,), self.now)
        self.env.replies = [_draft(3, title="Cron fleet reliability"),            # the topic's draft: a near-duplicate
                            _draft(3, title="Cron fleet health", chats=[1, 2, 3])]  # the refresh of the real one
        report = ap.detect(self.env, force=True)
        self.assertEqual(report["created"], [])
        self.assertEqual([g["project_id"] for g in report["grown"]], [made["id"]])
        self.assertEqual(len(m.managed_projects()), 1)
        self.assertEqual({k for k, p in store.chat_links().items() if p == made["id"]},
                         {("default", "r0"), ("default", "r1"), ("default", "r2")})


class MultiDayRetroTest(Base):
    def test_two_days_three_chats_is_a_topic_and_the_first_pass_looks_back(self):
        # Four topics he came back to on two distinct days each, before this build.
        for t, word in enumerate(("lamp", "orchid", "kayak", "ukulele")):
            for i, ago in enumerate((12, 12, 11)):
                _chat(self.con, "%s%d" % (word, i), "%s %s project" % (word.capitalize(), ("plan", "build", "fix")[i]),
                      "%s %s" % (word, word), (ago,), self.now)
        cl = ap.clusters(ap.list_chats(self.env.ro("default"), "default", self.now - 30 * DAY))
        self.assertEqual(sorted(next(iter(c.terms)) for c in cl), ["kayak", "lamp", "orchid", "ukulele"])
        self.assertTrue(all(c.days == 2 for c in cl))
        self.env.replies = [_draft(3, title="%s project" % w) for w in ("Kayak", "Lamp", "Orchid", "Ukulele")]
        report = ap.detect(self.env)  # no force: the first pass of a new build always runs
        self.assertTrue(report["first"])
        self.assertEqual(len(report["created"]), ap.MAX_CREATED_FIRST)
        self.assertEqual(self.env.manage().detector_get("version"), ap.VERSION)
        for made in report["created"]:
            d = self.env.store().detail(made["project_id"])
            self.assertTrue(d["rules"] and d["instructions"])
            self.assertEqual(d["files"][0]["name"], ap.CONTEXT_NAME)
        self.assertEqual(ap.detect(self.env)["skipped"], "recent")  # then the usual cadence
        self.env.now_value += ap.RUN_EVERY + 1
        later = ap.detect(self.env)
        self.assertFalse(later["first"])
        self.assertLessEqual(len(later["created"]), ap.MAX_CREATED)

    def test_the_last_run_time_reads_back(self):
        # Build 54 stored the time as a float and read it with an int default, so it always read 0: every restart
        # ran a pass, and RUN_EVERY never held.
        m = self.env.manage()
        m.detector_set("last_run", 1795881383.385946)
        self.assertEqual(m.detector_get("last_run", 0), 1795881383.385946)
        m.detector_set("version", 59)
        self.assertEqual((m.detector_get("version", 0), m.detector_get("version")), (59, 59))
        self.assertEqual(m.detector_get("rejected", {}), {})
        m.detector_set("rejected", [1])
        self.assertEqual(m.detector_get("rejected", {}), {})  # the wrong kind still reads as the default
        self.env.now_value += 1
        ap.detect(self.env, force=True)
        self.assertEqual(ap.detect(self.env)["skipped"], "recent")

    def test_a_dry_run_skips_a_project_with_nothing_to_read(self):
        # A project Hermes made whose chats are all older than the window, on the first pass of a new build: the
        # rules backfill has nothing to read, so the dry run leaves it out (and nothing is written).
        m = self.env.manage()
        made = m.create_project("Old rig", None, None, set())
        m.save_meta(made["id"], "chat", "kept", ["rig"], [], {}, 1)
        before = m.detector_get("version", 0)
        report = ap.detect(self.env, dry_run=True)
        self.assertEqual(report["would_grow"], [])
        self.assertEqual(m.detector_get("version", 0), before)
        self.assertEqual(self.env.prompts, [])

    def test_one_day_is_not_enough(self):
        for i in range(3):
            _chat(self.con, "x%d" % i, "Kiln firing %d" % i, "kiln firing", (5,), self.now)
        self.assertEqual(ap.clusters(ap.list_chats(self.env.ro("default"), "default", self.now - 30 * DAY)), [])

    def test_the_pass_runs_every_few_hours_and_soon_after_start(self):
        self.assertLessEqual(ap.RUN_EVERY, 6 * 3600)
        self.assertGreaterEqual(ap.RUN_EVERY, 4 * 3600)
        self.assertLessEqual(ap.START_DELAY, 300)
        self.assertTrue(2 <= ap.MAX_CREATED <= 3)


class StateDirGuardTest(unittest.TestCase):
    """Build 58's deploy ran install.sh from the test shell, so the live service adopted a test state dir."""

    def test_a_temporary_state_dir_never_reaches_the_service(self):
        env = {"TMPDIR": "/tmp", "HERMES_HOME": "/Users/x/.hermes",
               "HERMES_MOBILE_STATE_DIR": "/Users/x/.hermes/cache/scratch/hm58/st.sa4q"}
        merged, _, _, _ = install_env.merge({}, env)
        merged, note = install_env.guard_state_dir({}, merged, env)
        self.assertNotIn("HERMES_MOBILE_STATE_DIR", merged)
        self.assertIn("temporary", note)
        # One already baked into the service is dropped on the next install...
        existing = {"HERMES_MOBILE_STATE_DIR": "/Users/x/.hermes/cache/scratch/hm58/st.sa4q"}
        merged, _, _, _ = install_env.merge(existing, {"TMPDIR": "/tmp", "HERMES_HOME": "/Users/x/.hermes"})
        merged, note = install_env.guard_state_dir(existing, merged, {"HERMES_HOME": "/Users/x/.hermes"})
        self.assertNotIn("HERMES_MOBILE_STATE_DIR", merged)
        # ...while a real one is kept, even when the shell exports a test one.
        existing = {"HERMES_MOBILE_STATE_DIR": "/Users/x/hm-state"}
        merged, _, _, _ = install_env.merge(existing, env)
        merged, note = install_env.guard_state_dir(existing, merged, env)
        self.assertEqual(merged["HERMES_MOBILE_STATE_DIR"], "/Users/x/hm-state")
        # On purpose is allowed.
        allow = dict(env, HERMES_MOBILE_ALLOW_TEMP_STATE="1")
        merged, _, _, _ = install_env.merge({}, allow)
        self.assertIn("HERMES_MOBILE_STATE_DIR", install_env.guard_state_dir({}, merged, allow)[0])
        self.assertNotIn("HERMES_MOBILE_ALLOW_TEMP_STATE", merged)

    def test_transient(self):
        for p in ("/tmp/x", "/private/var/folders/ab/T/st.1", os.path.join(tempfile.gettempdir(), "y"),
                  "/somewhere/hermes-mobile-test-state-abc"):
            self.assertTrue(install_env.transient(p, {}), p)
        self.assertFalse(install_env.transient("/Users/x/.hermes/mobile", {"HERMES_HOME": "/Users/x/.hermes"}))


if __name__ == "__main__":
    unittest.main()
