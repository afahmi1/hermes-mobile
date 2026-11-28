import sqlite3
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _isolation  # noqa: F401,E402  (keeps the real ~/.hermes out of tests)
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import hermes_mobile_bridge as bridge  # noqa: E402


class AnsweredModelTests(unittest.TestCase):
    """The inbox shows who wrote the latest reply, not only the chat's saved model setting."""

    def setUp(self):
        self.con = sqlite3.connect(":memory:")
        self.con.row_factory = sqlite3.Row
        self.con.execute("CREATE TABLE session_model_usage (session_id TEXT, model TEXT, task TEXT, last_seen REAL)")
        self.con.executemany("INSERT INTO session_model_usage VALUES (?,?,?,?)", [
            ("chat", "claude-fable-5-2", None, 100),
            ("chat", "claude-opus-5-5", None, 200),           # latest real reply
            ("chat", "deepseek-flash", "background_review", 300),  # side task, ignored
            ("other", "", None, 50),                           # no model recorded
        ])

    def test_latest_reply_model_wins_and_side_tasks_are_ignored(self):
        con = self.con

        class Keep:
            def __getattr__(self, name): return getattr(con, name)
            def close(self): pass
        rows = [{"id": "chat", "profile": "default", "model": "claude-fable-5-2"},
                {"id": "other", "profile": "default", "model": "x"}]
        with patch.object(bridge, "_ro", lambda pid: Keep()):
            bridge.with_answered_models(rows)
        self.assertEqual(rows[0]["answered_model"], "claude-opus-5-5")
        self.assertEqual(rows[0]["model"], "claude-fable-5-2", "the saved setting is left as it is")
        self.assertNotIn("answered_model", rows[1])

    def test_missing_database_leaves_rows_alone(self):
        rows = [{"id": "chat", "profile": "default"}]
        with patch.object(bridge, "_ro", lambda pid: None):
            bridge.with_answered_models(rows)
        self.assertEqual(rows, [{"id": "chat", "profile": "default"}])


if __name__ == "__main__":
    unittest.main()
