"""bridge_silence: Hermes's "say nothing" markers are never shown in a chat or announced on the phone."""
import sys
import unittest
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / "Bridge")]

import bridge_silence as silence


class Markers(unittest.TestCase):
    def test_bare_and_wrapped_markers_are_silence(self):
        for text in ("[SILENT]", " [SILENT]\n", "NO_REPLY", "no reply", "`[SILENT]`", "```\n[SILENT]\n```",
                     "﻿[SILENT]", "[​SILENT]", "[ silent ]", "*NO_REPLY*", "[SILENT].", "[静默]"):
            self.assertTrue(silence.is_silent(text), repr(text))

    def test_a_bracketed_marker_with_a_note_is_silence(self):
        self.assertTrue(silence.is_silent("[SILENT] nothing new since the last run"))
        self.assertTrue(silence.is_silent("[SILENT]\n\nNothing new this tick."))

    def test_prose_is_not_silence(self):
        for text in ("", "   ", None, "Silent retry succeeded.", "SILENT mode is on for the printer.",
                     "I replied with [SILENT] last time, but this is a real answer.",
                     "Here is the answer.\n\nNO_REPLY"):
            self.assertFalse(silence.is_silent(text), repr(text))

    def test_a_marker_closing_a_real_reply_is_dropped(self):
        self.assertEqual("Here is the answer.", silence.strip_trailing("Here is the answer.\n\nNO_REPLY"))
        self.assertEqual("Done.\nAll green.", silence.strip_trailing("Done.\nAll green.\n`[SILENT]`\n"))
        self.assertEqual("[SILENT]", silence.strip_trailing("[SILENT]"))
        kept = "The flag is NO_REPLY in config."
        self.assertEqual(kept, silence.strip_trailing(kept))


if __name__ == "__main__":
    unittest.main()
