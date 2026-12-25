"""The bridge's Standby lists against the words of the contract itself, so neither side can move alone.

docs/voice/STANDBY.md comes to main with the app half. Until it is in the tree this skips; HM_STANDBY_CONTRACT=<file>
checks a copy that is somewhere else."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import os
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Bridge"))
import bridge_diagnostics as diag
import bridge_standby as standby

# Built before the contract had words for them (REPORT-e1.md proposes some). Each is compared from the day it has.
PENDING_KEYS = {"resume_order", "resume_starts", "resume_deactivate"}
PENDING_FEATURES = {"standby_diagnostics_v2"}
CONTRACT = Path(os.environ.get("HM_STANDBY_CONTRACT") or ROOT / "docs" / "voice" / "STANDBY.md")
SPAN = re.compile(r"`([^`]*)`|([()])|([^`()]+)")


def fields(text):
    """`why` (`user`, `intent`), `n` (integer) as {"why": ({"user", "intent"}, ...), "n": (set(), "integer")}."""
    found, name, depth = {}, None, 0
    for word, bracket, plain in SPAN.findall(text):
        depth += {"(": 1, ")": -1}.get(bracket, 0)
        if word and depth == 0:
            name, found[word] = word, (set(), [])
        elif word:
            found[name][0].add(word)
        elif plain and depth and name:
            found[name][1].append(plain.strip())
    return {name: (words, " ".join(notes)) for name, (words, notes) in found.items()}


@unittest.skipUnless(CONTRACT.is_file(), "docs/voice/STANDBY.md is not in this tree yet")
class Contract(unittest.TestCase):
    def section(self, number):
        text = CONTRACT.read_text(encoding="utf-8")
        found = re.search(r"(?ms)^## %d\. .*?(?=^## |\Z)" % number, text)
        self.assertIsNotNone(found, "section %d" % number)
        return found[0]

    def bullets(self, number, indent):
        """The section's bullets at one depth, their wrapped lines joined."""
        found = re.findall(r"(?m)^%s- (.*(?:\n%s  +(?!- ).*)*)" % (indent, indent), self.section(number))
        return [" ".join(bullet.split()) for bullet in found]

    def test_the_events_their_fields_and_their_words(self):
        events = {}
        for bullet in self.bullets(10, "  "):
            names, _, body = bullet.partition(": ")
            for event in re.findall(r"`(\w+)`", re.sub(r"\(.*?\)", "", names)):
                events[event] = fields(body)
        self.assertEqual({event: set(rules) for event, rules in diag.STANDBY_EVENTS.items()},
                         {event: set(found) for event, found in events.items()})
        ports = next(b for b in self.bullets(10, "") if b.startswith("`out` and `in` are port types"))
        ports = set(re.findall(r"`(\w+)`", ports.partition(":")[2]))
        states = set(re.findall(r"`(\w+)(?:\(reason\))?`", self.section(6).partition("States: ")[2].partition(".")[0]))
        for event, found in events.items():
            for field, (words, note) in found.items():
                rule = diag.STANDBY_EVENTS[event][field]
                words = ports if field in ("out", "in") else states if field == "state" else words
                with self.subTest(event=event, field=field):
                    if words:
                        self.assertEqual(words, set(rule[0] if isinstance(rule, list) else rule))
                    self.assertEqual(note.startswith("bool"), rule is bool)
                    if note.startswith("integer"):
                        self.assertIsInstance(rule, range)
                    limits = re.fullmatch(r"(\d+) (?:to|or) (\d+)", note)
                    if limits:
                        low, high = map(int, limits.groups())
                        self.assertEqual([False, True, True, False],
                                         [diag._fits(n, rule) for n in (low - 1, low, high, high + 1)])

    def test_what_version_2_adds(self):
        """Its own section, with "version 2" in the title and bullets like those of section 10."""
        text = CONTRACT.read_text(encoding="utf-8")
        found = re.search(r"(?m)^## (\d+)\. .*version 2", text)
        if not found:
            self.skipTest("the contract has no words for version 2 yet")
        events = {}
        for bullet in self.bullets(int(found[1]), "  "):
            names, _, body = bullet.partition(": ")
            for event in re.findall(r"`(\w+)`", names):
                events[event] = fields(body)
        self.assertEqual({event: set(rules) for event, rules in diag.STANDBY_ADDED.items()},
                         {event: set(said) for event, said in events.items()})
        for event, said in events.items():
            for field, (words, note) in said.items():
                rule = diag.STANDBY_ADDED[event][field]
                with self.subTest(event=event, field=field):
                    if words:
                        old = diag.STANDBY_EVENTS.get(event, {}).get(field, frozenset())
                        self.assertEqual(words, set(rule) - old)
                    self.assertEqual(note.startswith("bool"), rule is bool)
                    limits = re.match(r"(\d+) to (\d+)", note)
                    if limits:
                        low, high = map(int, limits.groups())
                        self.assertEqual([False, True, True, False],
                                         [diag._fits(n, rule) for n in (low - 1, low, high, high + 1)])

    def test_the_post(self):
        text = self.section(10)
        self.assertIn("at most %d rows" % diag.STANDBY_ROWS, text)
        self.assertIn("under %d bytes" % diag.MAX_BODY, text)
        self.assertIn("POST /m/diagnostics/standby", text)
        body = re.search(r"Body: `\{(.*?)\}`", text)[1]
        self.assertEqual({*diag.STANDBY_HEAD, "rows"}, set(re.findall(r'"(\w+)":', body)))

    def test_the_tuning_keys_and_limits(self):
        text = next(b for b in self.bullets(14, "") if b.startswith("Keys and limits"))
        found = {name: note for name, (_, note) in fields(text.partition("again): ")[2]).items()}
        self.assertLessEqual(set(standby.KEYS) - set(found), PENDING_KEYS)
        self.assertEqual(set(), set(found) - set(standby.KEYS))
        for key, (low, high) in standby.LIMITS.items():
            if key not in found:
                continue
            zero, _, limits = found[key].rpartition("or ")
            self.assertEqual([low, high], [float(n) for n in limits.split(" to ")], key)
            self.assertEqual(bool(zero), standby.allowed(key, 0) and not low <= 0 <= high, key)
        words = {name: words for name, (words, _) in fields(text.partition("again): ")[2]).items() if words}
        for key in (set(standby.WORDS) - {"recipe"}) & set(found):
            self.assertEqual(set(standby.WORDS[key]), words[key], key)
        recipes = re.findall(r"(?m)^\| `(\w+)` \|", self.section(5))
        self.assertEqual(list(standby.RECIPES), recipes)

    def test_the_gate_levels_a_key_alone_is_judged_by_are_the_apps(self):
        self.assertIn("gate_close must be below gate_open or both are dropped", " ".join(self.section(15).split()))
        app = CONTRACT.parents[2] / "App" / "Sources" / "Voice" / "WakeDetecting.swift"
        if not app.is_file():
            self.skipTest("the app's %s is not beside this contract" % app.name)
        own = dict(re.findall(r"(?m)^ *var (gateOpen|gateClose): Float = ([0-9.]+)$", app.read_text(encoding="utf-8")))
        self.assertEqual({"gateOpen": standby.GATE["gate_open"], "gateClose": standby.GATE["gate_close"]},
                         {name: float(level) for name, level in own.items()}, "WakeTuning's defaults moved: GATE too")

    def test_the_features_and_the_route(self):
        named = set(re.findall(r"`(standby_\w*v\d)`", CONTRACT.read_text(encoding="utf-8")))
        self.assertLessEqual(named, set(standby.FEATURES))
        self.assertLessEqual(set(standby.FEATURES) - named, PENDING_FEATURES)
        self.assertIn("`GET %s`" % standby.CONFIG_PATH, self.section(14))
        self.assertIn("`HERMES_MOBILE_STANDBY=1`", self.section(9))
        self.assertIn("`python3 Bridge/bridge_standby.py on`", self.section(9))


if __name__ == "__main__":
    unittest.main()
