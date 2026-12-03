"""bridge_push_watch: turns that finish anywhere in Hermes (desktop, T3, CLI, cron, background work) reach the phone.

A stub state.db with only the tables and columns the watcher reads stands in for Hermes; no gateway, no network.
APNs is a recording stub, and the clock is fake so quiet spells and lease ends are exact."""
import json
import sqlite3
import sys
import tempfile
import time
import unittest
from contextlib import closing
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "Bridge")]

import bridge_devices
import bridge_push
import bridge_push_watch as watch

TOKEN = "ab" * 32
ACCOUNT = "9f" * 32
SCHEMA = """
CREATE TABLE sessions (id TEXT PRIMARY KEY, source TEXT NOT NULL, parent_session_id TEXT, started_at REAL NOT NULL,
    ended_at REAL, end_reason TEXT, title TEXT, archived INTEGER NOT NULL DEFAULT 0);
CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, role TEXT NOT NULL,
    content TEXT, finish_reason TEXT, timestamp REAL NOT NULL, display_kind TEXT);
CREATE TABLE session_turn_leases (conversation_id TEXT PRIMARY KEY, holder TEXT NOT NULL, acquired_at REAL NOT NULL,
    expires_at REAL NOT NULL);
"""


class Hermes:
    """A bot's home with a writable stub state.db (the watcher only ever opens it read-only)."""

    def __init__(self, home, leases=True, clock=time.time):
        self.home, self.clock = Path(home), clock
        self.home.mkdir(parents=True, exist_ok=True)
        with closing(sqlite3.connect(self.home / "state.db")) as db, db:
            db.executescript(SCHEMA if leases else SCHEMA.split("CREATE TABLE session_turn_leases")[0])

    def run(self, sql, *args):
        with closing(sqlite3.connect(self.home / "state.db")) as db, db:
            return db.execute(sql, args).lastrowid

    def session(self, sid, source="local", title=None, parent=None, end_reason=None):
        self.run("INSERT INTO sessions(id, source, parent_session_id, started_at, end_reason, title) VALUES(?,?,?,?,?,?)",
                 sid, source, parent, 0, end_reason, title)

    def say(self, sid, role, content, finish=None, at=None, kind=None):
        return self.run("INSERT INTO messages(session_id, role, content, finish_reason, timestamp, display_kind) "
                        "VALUES(?,?,?,?,?,?)", sid, role, content, finish, self.clock() if at is None else at, kind)

    def lease(self, conv, at, until=None):
        self.run("INSERT OR REPLACE INTO session_turn_leases VALUES(?,?,?,?)", conv, "pid=1:turn", at,
                 at + 3600 if until is None else until)

    def release(self, conv):
        self.run("DELETE FROM session_turn_leases WHERE conversation_id=?", conv)


class Watching(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        base = Path(self.dir.name)
        self.now = [time.time()]
        self.hermes = Hermes(base / "hermes", clock=lambda: self.now[0])
        self.homes = {"default": self.hermes.home}
        self.devices = bridge_devices.Devices(base / "devices")
        self.devices.issue({"did": "dev1", "dev": "Phone", "issued": 0, "exp": int(time.time()) + 3600, "method": "local"})
        self.devices.set_push_token("dev1", TOKEN, "production", ACCOUNT)
        self.sent = []
        self.lineage = watch.Lineage(lambda: self.homes)
        self.pusher = bridge_push.Pusher(
            self.devices, config=lambda: bridge_push.Config("/k.p8", "K", "T", "com.example.app"),
            title=lambda p: "Frost", send=lambda url, headers, body: self.sent.append(json.loads(body)) or (200, ""),
            sign=lambda key, message: b"\x01" * 64, clock=lambda: self.now[0], inline=True,
            journal=base / "push" / "log.jsonl", chat_title=self.lineage.title, resolve=self.lineage.root)
        self.state = base / "push" / "watch.json"
        self.watcher = self.make()
        self.hermes.session("chat", title="Plate J")
        self.hermes.say("chat", "assistant", "An old reply nobody should hear about again.", "stop", at=self.now[0] - 50)
        self.watcher.tick()  # first sight: start from here

    def make(self):
        return watch.Watcher(self.pusher, lambda: self.homes, self.lineage, self.state, clock=lambda: self.now[0])

    def later(self, seconds=1.0):
        self.now[0] += seconds
        self.watcher.tick()

    def bodies(self):
        return [(s["kind"], s["aps"]["alert"]["title"], s["aps"]["alert"]["body"]) for s in self.sent]

    def test_two_finished_turns_in_one_scan_are_both_announced(self):
        self.hermes.say("chat", "user", "First task")
        self.hermes.say("chat", "assistant", "First reply.", "verification_required")
        self.hermes.say("chat", "user", "Second task")
        self.hermes.say("chat", "assistant", "Second reply.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual(["First reply.", "Second reply."], [body for _, _, body in self.bodies()])

    def test_requested_desktop_reply_survives_background_buzz_and_restart(self):
        self.hermes.session("work", source="desktop", title="Work")
        self.hermes.say("work", "user", "What is the result?")
        self.later()
        self.watcher = self.make()
        self.hermes.say("work", "user", "Background result is ready.", kind="process_complete")
        self.hermes.say("work", "assistant", "Background task finished.", "stop")
        self.later(watch.QUIET + 1)
        self.hermes.say("work", "assistant", "Here is your result.", "stop")
        self.later()
        self.watcher = self.make()  # the final-looking row is still waiting out its quiet period
        self.later(watch.QUIET)
        self.hermes.say("work", "assistant", "Unsolicited update.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual(["task", "reply", "reply"], [s["kind"] for s in self.sent])
        self.assertEqual(["default", "default", None], [s["aps"].get("sound") for s in self.sent])
        self.assertNotIn("What is the result?", self.state.read_text())

    def test_desktop_reply_on_another_profile_is_announced(self):
        home = Path(self.dir.name) / "bot"
        bot = Hermes(home, clock=lambda: self.now[0])
        self.homes["bot"] = home
        bot.session("other", source="gui")
        self.watcher.tick()
        bot.say("other", "assistant", "From the desktop.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual([("bot", "other")], [(s["profile"], s["session"]) for s in self.sent])

    def test_local_feed_catches_reply_without_a_stream_or_apns_key(self):
        self.pusher.config = lambda: None
        cursor, _ = self.pusher.local_events("dev1", None)
        self.hermes.say("chat", "assistant", "Done off phone.", "stop")
        self.later(watch.QUIET + 1)
        cursor, events = self.pusher.local_events("dev1", cursor)
        self.assertEqual([("reply", "Done off phone.")], [(e["kind"], e["body"]) for e in events])
        self.assertEqual((cursor, []), self.pusher.local_events("dev1", cursor))
        self.assertEqual([], self.sent)

    def test_history_is_never_announced(self):
        self.later(10)
        self.assertEqual([], self.sent)

    def test_desktop_turn_announces_once_when_its_lease_ends(self):
        self.hermes.lease("chat", self.now[0])
        self.hermes.say("chat", "user", "check the build")
        self.later()
        self.hermes.say("chat", "assistant", "Here's where it landed: green.", "verification_required")
        self.later(30)  # mid-turn: Hermes verifies and keeps going
        self.hermes.say("chat", "tool", "{}")
        self.hermes.say("chat", "assistant", "**All 789 tests pass.**\n\nDetails below.", "stop")
        self.later(30)
        self.assertEqual([], self.sent)  # the lease is still held
        self.hermes.release("chat")
        self.later()
        self.assertEqual([("reply", "Plate J", "All 789 tests pass.")], self.bodies())
        self.assertEqual("Frost · finished after 1 min", self.sent[0]["aps"]["alert"]["subtitle"])
        self.assertEqual(("default", "chat", 1), (self.sent[0]["profile"], self.sent[0]["session"], self.sent[0]["aps"]["badge"]))
        self.later(60)
        self.assertEqual(1, len(self.sent))

    def test_a_turn_too_quick_to_see_its_lease_waits_out_the_quiet_spell(self):
        self.hermes.say("chat", "assistant", "Done.", "stop")
        self.later(1)
        self.assertEqual([], self.sent)
        self.later(watch.QUIET)
        self.assertEqual([("reply", "Plate J", "Done.")], self.bodies())

    def test_an_expired_lease_ends_the_turn(self):
        # The gateway died mid-turn: its lease is never deleted, only outlived.
        self.hermes.lease("chat", self.now[0], until=self.now[0] + 5)
        self.hermes.say("chat", "assistant", "This turn did not complete. Some actions may already have run.")
        self.later(1)
        self.assertEqual([], self.sent)
        self.later(10)
        self.assertEqual([("failure", "Plate J", "This turn did not complete. Some actions may already have run.")],
                         self.bodies())
        self.assertEqual("Frost could not finish", self.sent[0]["aps"]["alert"]["subtitle"])

    def test_without_leases_a_running_turn_is_not_cut_short(self):
        self.homes = {"old": Path(self.dir.name) / "old"}
        old = Hermes(self.homes["old"], leases=False, clock=lambda: self.now[0])
        old.session("c2", title="Old Hermes")
        self.watcher.tick()
        old.say("c2", "assistant", "Checked once.", "verification_required")
        self.later(1)
        old.say("c2", "tool", "{}")  # still working
        self.later(3)
        old.say("c2", "assistant", "", "tool_calls")
        self.later(3)
        self.assertEqual([], self.sent)
        old.say("c2", "assistant", "All done.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual([("reply", "Old Hermes", "All done.")], self.bodies())

    def test_subagents_tools_and_messaging_apps_are_not_announced(self):
        for sid, source in (("sub", "subagent"), ("tg", "telegram"), ("tl", "tool"), ("gw", "gateway:discord")):
            self.hermes.session(sid, source=source, parent="chat" if source == "subagent" else None)
            self.hermes.say(sid, "assistant", "Report.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual([], self.sent)

    def test_background_result_turns_its_reply_into_a_finished_task(self):
        self.hermes.say("chat", "user", "[IMPORTANT: Background process proc_1 completed normally (exit code 0).",
                        kind="process_complete")
        self.later()
        self.hermes.lease("chat", self.now[0])
        self.later()
        self.hermes.say("chat", "assistant", "The Swift suites passed on the simulator.", "stop")
        self.hermes.release("chat")
        self.later()
        self.assertEqual([("task", "Plate J", "The Swift suites passed on the simulator.")], self.bodies())
        self.assertEqual("Frost · background task finished", self.sent[0]["aps"]["alert"]["subtitle"])

    def test_background_result_with_no_reply_is_announced_on_its_own(self):
        self.hermes.say("chat", "user", "[IMPORTANT: 1 background result]", kind="async_delegation_complete")
        self.later(watch.TASK_WAIT - 1)
        self.assertEqual([], self.sent)
        self.later(2)
        self.assertEqual([("task", "Plate J", bridge_push.FALLBACK["task"])], self.bodies())

    def test_a_background_check_in_that_says_nothing_is_not_announced(self):
        # Hermes ends a turn on [SILENT] when a background result has no news. 8 of 41 real pushes said only that.
        self.hermes.say("chat", "user", "[IMPORTANT: Background process proc_2 completed normally (exit code 0).",
                        kind="process_complete")
        self.hermes.lease("chat", self.now[0])
        self.later()
        self.hermes.say("chat", "assistant", "[SILENT]", "stop")
        self.hermes.release("chat")
        self.later(watch.TASK_WAIT + 5)
        self.assertEqual([], self.sent)
        self.assertEqual(0, self.pusher.badge())
        last = bridge_push.recent_decisions(Path(self.dir.name) / "push" / "log.jsonl")[-1]
        self.assertEqual(("task", "skipped", "Hermes chose not to reply"),
                         (last["kind"], last["outcome"], last["reason"]))

    def test_a_desktop_turn_that_says_nothing_is_not_announced(self):
        self.hermes.say("chat", "assistant", "NO_REPLY", "stop")
        self.later(watch.QUIET + 1)
        self.hermes.say("chat", "assistant", "Real news.\n\n[SILENT]", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual([("reply", "Plate J", "Real news.")], self.bodies())

    def test_a_result_inside_a_running_turn_is_part_of_that_turn(self):
        self.hermes.lease("chat", self.now[0])
        self.later()
        self.hermes.say("chat", "user", "[IMPORTANT: Background process done]", kind="process_complete")
        self.hermes.say("chat", "assistant", "Both builds are green.", "stop")
        self.hermes.release("chat")
        self.later()
        self.assertEqual([("reply", "Plate J", "Both builds are green.")], self.bodies())

    def test_tasks_turned_off_are_suppressed(self):
        self.devices.set_push_prefs("dev1", {"tasks": False})
        self.hermes.say("chat", "user", "[IMPORTANT: done]", kind="process_complete")
        self.later(watch.TASK_WAIT + 1)
        self.assertEqual([], self.sent)
        last = bridge_push.recent_decisions(Path(self.dir.name) / "push" / "log.jsonl")[-1]
        self.assertEqual(("task", "suppressed", "tasks are off on this device"),
                         (last["kind"], last["outcome"], last["reason"]))

    def test_writing_in_a_chat_reads_it(self):
        self.hermes.say("chat", "assistant", "Done.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual(1, self.pusher.badge())
        self.hermes.say("chat", "user", "thanks, now the next one")  # typed on the desktop
        self.later()
        self.assertEqual(0, self.pusher.badge())
        self.hermes.say("chat", "assistant", "On it.", "stop")
        self.later()
        self.hermes.say("chat", "user", "[model switched]", kind="model_switch")  # Hermes, not the person
        self.later(watch.QUIET + 1)
        self.assertEqual(1, self.pusher.badge())

    def test_turns_the_bridge_runs_are_left_to_it(self):
        self.pusher.live_turns = lambda: [("default", ("chat",), self.now[0] - 5, None)]
        self.hermes.say("chat", "assistant", "Phone reply.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual([], self.sent)

    def test_compressed_chat_opens_its_live_segment_and_keeps_its_title(self):
        self.hermes.run("UPDATE sessions SET end_reason='compression' WHERE id='chat'")
        self.hermes.session("chat-2", parent="chat")
        self.hermes.say("chat-2", "assistant", "Continued after compression.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual([("reply", "Plate J", "Continued after compression.")], self.bodies())
        self.assertEqual("chat-2", self.sent[0]["session"])  # the id the inbox lists
        self.assertEqual(0, self.pusher.read("default", "chat"))  # either id clears the one chat
        self.pusher.presence("dev1", False, visible=("default", "chat"))
        self.hermes.say("chat-2", "assistant", "More.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual(1, len(self.sent))  # on screen under the other segment's id: suppressed

    def test_a_restart_resumes_without_repeats_or_ancient_news(self):
        self.hermes.say("chat", "assistant", "Before the restart.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual(1, len(self.sent))
        self.hermes.say("chat", "assistant", "While the bridge was down, long ago.", "stop",
                        at=self.now[0] - watch.CATCH_UP - 60)
        self.hermes.session("chat3", title="Second")
        self.hermes.say("chat3", "assistant", "While the bridge was down, just now.", "stop")
        self.watcher = self.make()  # a new process: the read position comes from watch.json
        self.later(watch.QUIET + 1)
        self.assertEqual(["Before the restart.", "While the bridge was down, just now."], [b[2] for b in self.bodies()])

    def test_restart_during_quiet_spell_keeps_only_outstanding_reply(self):
        self.hermes.session("done", title="Done")
        self.hermes.say("chat", "assistant", "Waiting for quiet.", "stop")
        self.hermes.say("done", "assistant", "Already settled.", "stop", at=self.now[0] - 10)
        self.later()
        self.watcher = self.make()
        self.later(watch.QUIET)
        self.watcher = self.make()
        self.later()
        self.assertEqual(["Already settled.", "Waiting for quiet."], [b[2] for b in self.bodies()])

    def test_restart_with_pending_background_result(self):
        self.hermes.say("chat", "user", "Finished processing.", kind="process_complete")
        self.later()
        self.watcher = self.make()
        self.later(watch.TASK_WAIT)
        self.assertEqual(["task"], [b[0] for b in self.bodies()])

    def test_restart_while_waiting_for_lease_release(self):
        self.hermes.lease("chat", self.now[0])
        self.hermes.say("chat", "assistant", "Checked it twice.", "tool_calls")
        self.later()
        self.hermes.release("chat")
        self.watcher = self.make()
        self.later()
        self.assertEqual(["Checked it twice."], [b[2] for b in self.bodies()])

    def test_a_missing_or_broken_database_never_raises(self):
        self.homes = {"default": self.hermes.home, "ghost": Path(self.dir.name) / "nowhere"}
        (self.hermes.home / "state.db").write_bytes(b"not a database")
        self.later(watch.QUIET + 1)
        self.assertEqual([], self.sent)

    def test_delegate_sessions_hidden_rows_and_inactive_rows_are_ignored(self):
        # Real Hermes state.db has model_config/hidden on sessions and active/_compressed_summary on messages.
        self.hermes.run("ALTER TABLE sessions ADD COLUMN model_config TEXT")
        self.hermes.run("ALTER TABLE sessions ADD COLUMN hidden INTEGER DEFAULT 0")
        self.hermes.run("ALTER TABLE messages ADD COLUMN active INTEGER DEFAULT 1")
        self.hermes.run("ALTER TABLE messages ADD COLUMN _compressed_summary INTEGER DEFAULT 0")
        self.hermes.run("INSERT INTO sessions(id, source, started_at, model_config) VALUES(?,?,?,?)",
                        "del1", "desktop", 0, json.dumps({"_delegate_from": "chat"}))
        self.hermes.say("del1", "assistant", "Subagent report.", "stop")
        self.hermes.run("INSERT INTO sessions(id, source, started_at, hidden) VALUES(?,?,?,?)",
                        "hid1", "desktop", 0, 1)
        self.hermes.say("hid1", "assistant", "Hidden session reply.", "stop")
        self.hermes.say("chat", "assistant", "[This response was interrupted by a user correction.]", kind="hidden")
        mid = self.hermes.say("chat", "assistant", "Rewound reply.", "stop")
        self.hermes.run("UPDATE messages SET active=0 WHERE id=?", mid)
        mid2 = self.hermes.say("chat", "assistant", "Summary.", "stop")
        self.hermes.run("UPDATE messages SET _compressed_summary=1 WHERE id=?", mid2)
        self.later(watch.QUIET + 1)
        self.assertEqual([], self.sent)

    def test_failed_turn_display_kind_and_length_finish_reason(self):
        self.hermes.say("chat", "assistant", "Something broke.", kind="failed_turn")
        self.later(watch.QUIET + 1)
        self.assertEqual([("failure", "Plate J", "Something broke.")], self.bodies())
        self.hermes.say("chat", "assistant", "Long reply that hit max tokens.", "length")
        self.later(watch.QUIET + 1)
        self.assertEqual([("failure", "Plate J", "Something broke."),
                          ("reply", "Plate J", "Long reply that hit max tokens.")], self.bodies())

    def test_background_result_with_lease_already_acquired_still_announces_as_task(self):
        # Hermes acquires the turn lease before inserting async_delegation_complete, so the lease is already held
        # on the first tick that sees the row.
        self.hermes.lease("chat", self.now[0])
        self.hermes.say("chat", "user", "[ASYNC DELEGATION BATCH COMPLETE]", kind="async_delegation_complete")
        self.later()
        self.hermes.say("chat", "assistant", "Both subagents finished.", "stop")
        self.hermes.release("chat")
        self.later()
        self.assertEqual([("task", "Plate J", "Both subagents finished.")], self.bodies())

    def test_tool_work_clears_stale_pending_row_without_leases(self):
        self.homes = {"old": Path(self.dir.name) / "old2"}
        old = Hermes(self.homes["old"], leases=False, clock=lambda: self.now[0])
        old.session("c3", title="Slow Tool")
        self.watcher.tick()
        old.say("c3", "assistant", "Let me check that.", "verification_required")
        self.later(1)
        old.say("c3", "tool", "{}")
        self.later(watch.QUIET + 10)  # slow tool: must not leak the stale pre-tool row
        self.assertEqual([], self.sent)
        old.say("c3", "assistant", "Verified and done.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual([("reply", "Slow Tool", "Verified and done.")], self.bodies())

    def test_a_turn_that_ends_on_a_tool_call_message_still_announces_its_last_words(self):
        # 94 turns in a week of real data ended with a tool_calls row carrying text, or a row with no reason.
        self.hermes.lease("chat", self.now[0])
        self.later()
        self.hermes.say("chat", "assistant", "Checked twice, nothing changed, so I'm closing this out.", "tool_calls")
        self.hermes.say("chat", "tool", "{}")
        self.later(5)
        self.assertEqual([], self.sent)  # still running
        self.hermes.release("chat")
        self.later()
        self.assertEqual([("reply", "Plate J", "Checked twice, nothing changed, so I'm closing this out.")],
                         self.bodies())
        self.hermes.lease("chat", self.now[0])  # a later turn that writes nothing new announces nothing
        self.later()
        self.hermes.release("chat")
        self.later(watch.QUIET + 1)
        self.assertEqual(1, len(self.sent))

    def test_archived_chats_do_not_notify(self):
        self.hermes.session("old", title="Put away")
        self.hermes.run("UPDATE sessions SET archived=1 WHERE id='old'")
        self.hermes.say("old", "assistant", "A cron reply in an archived chat.", "stop")
        self.later(1)
        self.later(watch.QUIET + 1)
        self.assertEqual([], self.sent)

    def test_db_reset_recovers_cursor_instead_of_going_silent(self):
        self.hermes.say("chat", "assistant", "First.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual(1, len(self.sent))
        # Simulate state.db being recreated with lower message IDs.
        (self.hermes.home / "state.db").unlink()
        self.hermes = Hermes(self.hermes.home, clock=lambda: self.now[0])
        self.hermes.session("fresh", title="Fresh")
        self.later()  # resets cursor to 0
        self.hermes.say("fresh", "assistant", "After reset.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual(["First.", "After reset."], [b[2] for b in self.bodies()])

    def test_compressed_chat_keeps_one_thread_id_across_segments(self):
        self.hermes.say("chat", "assistant", "Before compression.", "stop")
        self.later(watch.QUIET + 1)
        self.hermes.run("UPDATE sessions SET end_reason='compression' WHERE id='chat'")
        self.hermes.session("chat-2", parent="chat")
        self.hermes.say("chat-2", "assistant", "After compression.", "stop")
        self.later(watch.QUIET + 1)
        self.assertEqual(self.sent[0]["aps"]["thread-id"], self.sent[1]["aps"]["thread-id"])


if __name__ == "__main__":
    unittest.main()
