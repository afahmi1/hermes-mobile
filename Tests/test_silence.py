"""bridge_silence: Hermes's "say nothing" markers are never shown in a chat or announced on the phone, and a real
answer is never mistaken for one."""
import sys
import unittest
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / "Bridge")]

import bridge_silence as silence


class Markers(unittest.TestCase):
    def test_unmistakable_tokens_are_silence_everywhere(self):
        for text in ("[SILENT]", " [SILENT]\n", "NO_REPLY", "`[SILENT]`", "```\n[SILENT]\n```", "\ufeff[SILENT]",
                     "[\u200bSILENT]", "[ silent ]", "*NO_REPLY*", "[SILENT].", "[静默]"):
            self.assertTrue(silence.is_silent(text), repr(text))
            self.assertTrue(silence.is_silent(text, autonomous=True), repr(text))

    def test_a_persons_question_never_loses_its_answer(self):
        # In a chat someone is talking in, these are answers. (An audit of the first version found each one
        # dropped whole, from the notification and from the transcript.)
        for text in ("Silent.", "No reply.", "no reply", "SILENT", "沉默",
                     "[SILENT] mode is now on.\n\n1. Printer fan off\n2. Chime off",
                     "**[SILENT]** means the agent chose not to answer. Here is how it works.",
                     "[SILENT]\n\nNothing new this tick.", "Here is the answer.\n\nNO_REPLY"):
            self.assertFalse(silence.is_silent(text), repr(text))

    def test_autonomous_turns_use_hermes_own_looser_rule(self):
        for text in ("SILENT", "no reply", "[SILENT] nothing new since the last run",
                     "[SILENT]\n\nNothing new this tick.", "2 deals filtered\n\n[SILENT]"):
            self.assertTrue(silence.is_silent(text, autonomous=True), repr(text))
        for text in ("Silent retry succeeded.", "SILENT mode is on for the printer.",
                     "I replied with [SILENT] last time, but this is a real answer."):
            self.assertFalse(silence.is_silent(text, autonomous=True), repr(text))

    def test_prose_and_nothing_are_not_silence(self):
        for text in ("", "   ", None, 7):
            self.assertFalse(silence.is_silent(text), repr(text))
            self.assertFalse(silence.is_silent(text, autonomous=True), repr(text))

    def test_a_token_closing_a_real_reply_is_dropped(self):
        self.assertEqual("Here is the answer.", silence.strip_trailing("Here is the answer.\n\nNO_REPLY"))
        self.assertEqual("Done.\nAll green.", silence.strip_trailing("Done.\nAll green.\n`[SILENT]`\n"))
        self.assertEqual("    code", silence.strip_trailing("    code\nNO_REPLY\n\u2060"))
        self.assertEqual("Done.", silence.strip_trailing("Done.\n[SI\u200bLENT]"))
        self.assertFalse(silence.is_silent("\u200b", autonomous=True))
        self.assertEqual("[SILENT]", silence.strip_trailing("[SILENT]"))
        for kept in ("The flag is NO_REPLY in config.", "The build is\nsilent.", "Did they answer?\nNo reply."):
            self.assertEqual(kept, silence.strip_trailing(kept))


if __name__ == "__main__":
    unittest.main()
