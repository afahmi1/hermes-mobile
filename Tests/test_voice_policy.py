"""Deterministic speech policy coverage, without sockets or threads."""
import _isolation  # noqa: F401
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
from bridge_voice import SpeechPolicy, Write


class Clock:
    now = 0.0

    def __call__(self):
        return self.now


class VoicePolicy(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()
        self.policy = SpeechPolicy(self.clock)

    def push(self, event, **fields):
        return self.policy.handle(event, fields)

    def at(self, now):
        self.clock.now = now
        return self.policy.tick()

    def test_no_acknowledgement_is_spoken(self):
        self.assertEqual(self.policy.deadline(), float("inf"))
        for now in (0.7, 3, 12):
            self.assertEqual(self.at(now), [])  # silence alone is not speech
        self.assertEqual(self.policy.deadline(), float("inf"))

    def test_tool_start_speaks_nothing_until_first_progress_line(self):
        for tool in ("web_search", "search_files", "execute_code", "browser_click", "delegate_task"):
            with self.subTest(tool=tool):
                self.clock.now = 0
                policy = SpeechPolicy(self.clock)
                self.assertEqual(policy.handle("tool.started", {"tool_name": tool}), [])
                self.assertEqual(policy.deadline(), 4.0)
                self.clock.now = 3.999
                self.assertEqual(policy.tick(), [])
                self.clock.now = 4.0
                writes = policy.tick()
                self.assertEqual([w.kind for w in writes], ["progress"])
                self.assertEqual(policy.deadline(), 14.0)

    def test_progress_waits_four_seconds_throttles_ten_and_alternates(self):
        self.clock.now = 0.25
        self.push("tool.started", tool_name="web_search")
        self.assertEqual(self.at(4.249), [])
        first = Write("Still researching, looking through sources now.", "progress", flush=True)
        later = Write("Still researching, comparing what I found.", "progress", flush=True)
        self.assertEqual(self.at(4.25), [first])
        self.assertEqual(self.at(14.249), [])
        self.assertEqual(self.at(14.25), [later])
        self.assertEqual(self.at(24.25), [first])
        self.push("tool.completed", tool_name="web_search", preview="never spoken")
        self.assertEqual(self.at(100), [])

    def test_only_live_reply_text_suppresses_progress(self):
        for event in ("reasoning.delta", "thinking.delta", "status", "notice", "subagent", "tool.output"):
            self.assertEqual(self.push(event, text="Ignore this", delta="Ignore this"), [])
        self.assertEqual(self.push("message.delta", delta="<thi"), [])
        self.assertEqual(self.push("message.delta", delta="nk>hidden</thi"), [])
        self.assertEqual(self.at(0.7), [])
        self.assertEqual(self.push("tool.started", tool_name="web_extract", preview="Don't read this"), [])
        self.assertEqual(self.at(4.7), [Write("Still researching, reading through the details now.", "progress", flush=True)])
        self.assertEqual(self.push("message.delta", delta="nk>Actual answer "), [Write("Actual answer ")])
        self.assertEqual(self.at(40), [])

    def test_reply_before_tool_start_seals_the_pending_piece(self):
        self.assertEqual(self.push("message.delta", delta="I will che"), [Write("I will ")])
        self.assertEqual(self.push("message.delta", delta="ck"), [])
        self.assertEqual(self.push("tool.started", tool_name="read_file"), [Write("check"), Write(flush=True)])
        self.assertEqual(self.at(120), [])
        self.assertEqual(self.push("message.delta", delta="It worked."), [Write("It ")])
        self.assertEqual(self.push("run.completed", output="Don't read the terminal copy."),
                         [Write("worked."), Write(flush=True), Write(done=True)])
        self.assertEqual(self.push("message.delta", delta="Late text."), [])

    def test_cap_finishes_sentence_across_deltas_and_drops_rest(self):
        lead = " ".join(["word"] * 59) + " "
        self.assertEqual(self.push("message.delta", delta=lead + "Dr"), [Write(lead)])
        self.assertEqual(self.push("message.delta", delta=". Lin confirm"), [Write("Dr. Lin ")])
        self.assertEqual(self.push("message.delta", delta="ed it. Extra words should stay in chat."),
                         [Write("confirmed it."), Write(flush=True), Write("The rest is in the chat.", flush=True)])
        self.assertEqual(self.push("message.delta", delta="More chat-only text."), [])
        self.assertEqual(self.push("run.completed"), [Write(done=True)])

    def test_cap_waits_for_sentence_not_tool_boundary_or_partial_last_word(self):
        text = "word " * 60
        self.assertEqual(self.push("message.delta", delta=text), [Write(text)])
        self.assertEqual(self.push("tool.started", tool_name="terminal"), [Write(flush=True)])
        self.assertEqual(self.push("message.delta", delta="continues"), [])
        self.assertEqual(self.push("run.completed"), [Write("continues"), Write(flush=True),
                                                      Write("The rest is in the chat.", flush=True), Write(done=True)])

    def test_fenced_code_is_replaced_once_even_with_a_prompt_mid_block(self):
        self.assertEqual(self.push("message.delta", delta="Here:\n``"), [Write("Here:\n")])
        self.assertEqual(self.push("message.delta", delta="`python\nprint('don't read')\n"), [Write("It's on screen. ")])
        self.assertEqual(self.push("approval.request", description="read the selected file.", command="not the description"),
                         [Write(flush=True), Write("Hermes wants approval to read the selected file; you can answer on screen.",
                                                   "prompt", flush=True)])
        self.assertEqual(self.push("message.delta", delta="more code\n```\nAll done. "), [Write("\nAll done. ")])
        self.assertEqual(self.policy.words, 6)

    def test_clarify_is_one_prompt_and_terminal_content_is_never_spoken(self):
        self.assertEqual(self.push("clarify.request", question="Which branch?", choices=["main", "feature"]),
                         [Write("Hermes asks Which branch; you can answer on screen.", "prompt", flush=True)])
        for terminal in ("run.failed", "run.cancelled"):
            policy = SpeechPolicy(self.clock)
            self.assertEqual(policy.handle(terminal, {"error": "Don't read errors"}), [Write(done=True)])
            self.assertEqual(policy.tick(30), [])
