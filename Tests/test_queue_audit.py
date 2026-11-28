"""Regressions from the 2026-11-28 queue/guide audit (build 65)."""
import ast
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _isolation  # noqa: F401,E402
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_transcript as transcript  # noqa: E402
import bridge_turns as engine  # noqa: E402


class LockTests(unittest.TestCase):
    def test_nothing_awaits_while_holding_the_turns_lock(self):
        # TURNS_LOCK is a plain threading.Lock taken on the event loop's only thread. An await inside it lets another
        # coroutine block the loop on the same lock, and the holder never resumes: every live reply froze.
        tree = ast.parse(Path(engine.__file__).read_text())
        bad = [sub.lineno for node in ast.walk(tree) if isinstance(node, (ast.With, ast.AsyncWith))
               and any("TURNS_LOCK" in ast.unparse(i.context_expr) for i in node.items)
               for sub in ast.walk(node) if isinstance(sub, ast.Await)]
        self.assertEqual(bad, [], "await inside `with TURNS_LOCK` at lines %s" % bad)


class DocumentNoteTests(unittest.TestCase):
    def test_document_notes_are_not_shown_as_the_persons_words(self):
        root = Path(tempfile.mkdtemp())
        for name, mime, body in [("report.pdf", "application/pdf", b"%PDF"), ("notes.md", "text/markdown", b"# a\nb"),
                                 ("clip.mov", "video/quicktime", b"x"), ("data.zip", "application/zip", b"PK")]:
            path = root / name
            path.write_bytes(body)
            text = "please look\n\n" + engine._document_note({"path": str(path), "mime": mime}, name)
            shown, found = transcript._refs(text, [root])
            self.assertEqual(shown, "please look", name)
            self.assertEqual([f["name"] for f in found], [name])
            gone, _ = transcript._refs(text, [Path("/nonexistent-root")])
            self.assertEqual(gone, "please look\n\n📎 " + name, "a missing file still leaves only a file chip")


class ClarifyTests(unittest.TestCase):
    def _turn(self):
        turn = engine.Turn("default", Path("."), "chat", "", {})
        turn.clarify = {"request_id": "q1", "question": "Which one?"}
        return turn

    def test_a_queued_message_is_not_taken_as_the_answer(self):
        turn = self._turn()
        with patch.object(engine, "answer_clarify") as answer, patch.object(engine, "run", lambda coro: coro.close() or "queued"):
            self.assertEqual(engine.follow_up(turn, "queue", "next thing"), "queued")
        answer.assert_not_called()

    def test_a_guide_still_answers_the_open_question(self):
        turn = self._turn()
        with patch.object(engine, "answer_clarify") as answer:
            out = engine.follow_up(turn, "steer", "the second one")
        answer.assert_called_once()
        self.assertTrue(out["answered"])


if __name__ == "__main__":
    unittest.main()
