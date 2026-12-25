"""Standby tuning (docs/voice/STANDBY.md, section 14): the file, its limits and the command line that edits it."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import json
import os
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch

BRIDGE = Path(__file__).resolve().parents[1] / "Bridge"
sys.path.insert(0, str(BRIDGE))
import bridge_standby as standby

# The contract's keys and limits, written out.
LIMITS = {
    "threshold": (-2.0, 0.0), "first_look_s": (0.5, 2.0), "look_every_s": (0.25, 2.0), "stop_after_s": (1, 10),
    "tail_every_s": (1, 10), "cooldown_s": (0.5, 10), "lead_ms": (0, 500), "gate_open": (0.1, 0.95),
    "gate_close": (0.05, 0.9), "beat_every_s": (60, 3600), "resume_starts": (1, 6),
}
RECIPES = ("par_mix",)
WORDS = {"recipe": RECIPES, "resume_order": ("activate_first", "engine_first"),
         "resume_deactivate": ("never", "after_failed_start")}
FULL = {"threshold": -0.5, "first_look_s": 0.8, "look_every_s": 0.5, "stop_after_s": 4, "tail_every_s": 0,
        "cooldown_s": 3, "lead_ms": 250, "gate_open": 0.6, "gate_close": 0.3, "beat_every_s": 120,
        "recipe": "par_mix", "resume_order": "engine_first", "resume_starts": 6, "resume_deactivate": "after_failed_start"}
# The gate closes below the level it opens at (section 15), so on these two limits a key needs the other one beside it.
BESIDE = {("gate_open", 0.1): {"gate_close": 0.05}, ("gate_close", 0.9): {"gate_open": 0.95}}
# (gate_open, gate_close), None for a key that is not there: judged by the app's own 0.5 and 0.35.
GATES_THAT_WORK = ((0.6, 0.3), (0.5, 0.49), (0.95, 0.9), (0.1, 0.05), (0.36, None), (0.95, None), (None, 0.49),
                   (None, 0.05), (None, None))
GATES_THAT_DO_NOT = ((0.5, 0.5), (0.3, 0.6), (0.1, 0.9), (0.4, 0.41), (0.35, None), (0.1, None), (None, 0.5),
                     (None, 0.9))


def gates(level_open, close):
    return {key: value for key, value in (("gate_open", level_open), ("gate_close", close)) if value is not None}


class Tuning(unittest.TestCase):
    def setUp(self):
        self.state = Path(self.enterContext(tempfile.TemporaryDirectory())) / "mobile"
        self.state.mkdir()
        self.path = self.state / "standby.json"
        self.enterContext(patch.dict(os.environ, HERMES_MOBILE_STATE_DIR=str(self.state)))
        self.enterContext(patch("hm_project._service_env", return_value={}))  # not the service installed on this Mac

    def read(self, saved):
        self.path.write_text(saved if isinstance(saved, str) else json.dumps(saved))
        return standby.tuning(self.path)

    def run_cli(self, *argv):
        with redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
            try:
                code = standby.main(list(argv))
            except SystemExit as exc:
                code = exc.code
        return code, out.getvalue(), err.getvalue()

    def files(self):
        return sorted(p.name for p in self.state.iterdir())


class Reading(Tuning):
    def test_the_keys_and_limits_are_the_contracts(self):
        self.assertEqual((LIMITS, RECIPES, WORDS), (standby.LIMITS, standby.RECIPES, standby.WORDS))
        self.assertEqual(FULL, self.read(FULL))
        self.assertEqual({*LIMITS, *WORDS}, set(FULL))
        self.assertEqual({*LIMITS, *WORDS}, set(standby.KEYS))

    def test_values_on_a_limit_stay_and_values_outside_are_dropped(self):
        for key, (low, high) in LIMITS.items():
            for value in (low, high, 4 if key == "resume_starts" else (low + high) / 2):
                saved = {key: value, **BESIDE.get((key, value), {})}
                self.assertEqual(saved, self.read(saved), (key, value))
            for value in (low - 0.01, high + 0.01, -1e9, 1e9):
                self.assertEqual({"recipe": "par_mix"}, self.read({key: value, "recipe": "par_mix"}), (key, value))
        self.assertEqual({"tail_every_s": 0}, self.read({"tail_every_s": 0}))
        for value in (0.5, -0.5, 0.99):
            self.assertEqual({}, self.read({"tail_every_s": value}), value)

    def test_the_way_back_after_an_interruption_takes_its_own_words_and_whole_numbers(self):
        for key in ("resume_order", "resume_deactivate"):
            for word in WORDS[key]:
                self.assertEqual({key: word}, self.read({key: word}))
            others = {word for words in WORDS.values() for word in words} - set(WORDS[key])
            for value in (*others, "", WORDS[key][0].upper(), WORDS[key][0] + " ", 1, True, None, [WORDS[key][0]], {}):
                self.assertEqual({"threshold": -1}, self.read({"threshold": -1, key: value}), (key, value))
        for starts in range(1, 7):
            self.assertEqual({"resume_starts": starts}, self.read({"resume_starts": starts}))
        for value in (0, 7, 2.5, 3.0, "3", True):
            self.assertEqual({}, self.read({"resume_starts": value}), value)

    def test_the_wrong_type_and_unknown_keys_are_dropped_and_the_rest_stays(self):
        for key in LIMITS:
            for value in (True, False, None, "0.5", [0.5], {"a": 1}):
                self.assertEqual({"recipe": "par_mix"}, self.read({"recipe": "par_mix", key: value}), (key, value))
        for value in ("par_mix_hq", "par_mx", "PAR_MIX", "", "par_mix ", 1, True, None, ["par_mix"], {"par_mix": 1}):
            self.assertEqual({"threshold": -1}, self.read({"threshold": -1, "recipe": value}), value)
        self.assertEqual({"threshold": -1}, self.read({"threshold": -1, "phrase": "hey", "quiet_frames": 3, "v": 1}))

    def test_a_gate_that_would_not_close_below_its_opening_is_dropped_whole(self):
        for pair in GATES_THAT_WORK:
            self.assertEqual({"lead_ms": 100, **gates(*pair)}, self.read({"lead_ms": 100, **gates(*pair)}), pair)
        for pair in GATES_THAT_DO_NOT:
            self.assertEqual({"lead_ms": 100}, self.read({"lead_ms": 100, **gates(*pair)}), pair)
        # A value outside its own limits is dropped first, and what is left is a key alone.
        self.assertEqual({"gate_open": 0.6}, self.read({"gate_open": 0.6, "gate_close": 5}))
        self.assertEqual({}, self.read({"gate_open": 0.3, "gate_close": -1}))
        self.assertEqual({"gate_close": 0.3}, self.read({"gate_open": "0.2", "gate_close": 0.3}))

    def test_a_missing_or_broken_file_means_defaults(self):
        self.assertEqual({}, standby.tuning(self.path))
        for saved in ("", "{", "null", "[]", '"threshold"', "1", "{}", '{"threshold": -0.5', "[" * 200_000, "9" * 5000,
                      '{"threshold": NaN}', '{"threshold": -Infinity}', '{"threshold": -1e999}'):
            self.assertEqual({}, self.read(saved), saved[:30])
        self.path.write_bytes(b'\xff\xfe{"threshold": -0.5}')
        self.assertEqual({}, standby.tuning(self.path))
        self.path.unlink()
        self.path.mkdir()
        self.assertEqual({}, standby.tuning(self.path))

    def test_the_state_folder_is_the_diagnostics_readers(self):
        import bridge_diagnostics
        self.assertEqual(self.path, standby.state_file())
        with patch.dict(os.environ, {"HERMES_HOME": "/bots/profiles/work"}, clear=True), \
                patch("hm_project._service_env", return_value={}):
            self.assertEqual(Path("/bots/mobile/standby.json"), standby.state_file())
            self.assertEqual(bridge_diagnostics.default_path("standby").parents[1], standby.state_file().parent)


class CommandLine(Tuning):
    def test_set_adds_to_what_is_there_and_clear_empties_it(self):
        self.assertEqual(0, self.run_cli("set", "threshold=-0.5")[0])
        self.assertEqual({"threshold": -0.5}, standby.tuning(self.path))
        code, out, _ = self.run_cli("set", "tail_every_s=0", "lead_ms=250", "recipe=par_mix")
        self.assertEqual((0, {"threshold": -0.5, "tail_every_s": 0, "lead_ms": 250, "recipe": "par_mix"}),
                         (code, standby.tuning(self.path)))
        self.assertEqual({"threshold": -0.5, "tail_every_s": 0, "lead_ms": 250, "recipe": "par_mix"},
                         json.loads(self.path.read_text()))
        self.assertRegex(out, r"(?m)^  threshold +-0\.5 ")
        self.assertEqual(0, self.run_cli("set", "threshold=-1")[0])
        self.assertEqual(-1, standby.tuning(self.path)["threshold"])
        self.assertEqual((0, ["standby.json"]), (self.run_cli("clear")[0], self.files()))
        self.assertEqual(({}, {}), (standby.tuning(self.path), json.loads(self.path.read_text())))
        self.assertEqual(0o600, stat.S_IMODE(self.path.stat().st_mode))

    def test_every_key_can_be_set_to_both_its_limits(self):
        for key, limits in LIMITS.items():
            for value in limits:
                wanted = {key: value, **BESIDE.get((key, value), {})}
                self.assertEqual(0, self.run_cli("set", *("%s=%s" % pair for pair in wanted.items()))[0], (key, value))
                self.assertEqual(wanted, standby.tuning(self.path))
                self.run_cli("clear")

    def test_set_refuses_a_gate_that_would_not_close_below_its_opening(self):
        def pairs(values):
            return ["%s=%s" % pair for pair in values.items()]
        for pair in GATES_THAT_WORK[:-1]:
            self.assertEqual(0, self.run_cli("set", *pairs(gates(*pair)))[0], pair)
            self.assertEqual(gates(*pair), json.loads(self.path.read_text()), pair)
            self.run_cli("clear")
        self.path.unlink()
        for pair in GATES_THAT_DO_NOT:
            code, out, err = self.run_cli("set", "lead_ms=100", *pairs(gates(*pair)))
            self.assertEqual((2, "", []), (code, out, self.files()), pair)
            self.assertRegex(err, r"^gate_close .* must be below gate_open .*\. Nothing was changed\.\n$", pair)

    def test_set_judges_a_gate_by_what_the_file_already_holds(self):
        self.run_cli("set", "gate_open=0.6", "gate_close=0.55")
        before = self.path.read_bytes()
        for wrong in ("gate_open=0.5", "gate_open=0.55", "gate_close=0.6", "gate_close=0.7"):
            self.assertEqual((2, before), (self.run_cli("set", wrong)[0], self.path.read_bytes()), wrong)
        self.assertEqual(0, self.run_cli("set", "gate_open=0.8")[0])
        self.assertEqual(0, self.run_cli("set", "gate_close=0.7")[0])
        self.assertEqual({"gate_open": 0.8, "gate_close": 0.7}, standby.tuning(self.path))
        self.assertEqual(0, self.run_cli("set", "gate_close=0.1", "gate_open=0.2")[0])  # in any order, as one change
        self.assertEqual({"gate_open": 0.2, "gate_close": 0.1}, standby.tuning(self.path))

    def test_bad_input_changes_nothing_and_exits_2(self):
        bad = ["threshold=0.1", "threshold=-2.5", "threshold=", "threshold", "=1", "", "threshold=low", "threshold=nan",
               "threshold=-inf", "threshold=true", "threshold=-0.5x", "threshold=-1_0", "treshold=-0.5",
               "THRESHOLD=-0.5", "tail_every_s=0.5", "lead_ms=501", "gate_open=1", "recipe=par_mix_hq",
               "recipe=par_mx", "recipe=", "v=1", "threshold==-1", "resume_starts=0", "resume_starts=7",
               "resume_starts=2.5", "resume_starts=3.0", "resume_order=engine", "resume_order=", "resume_order=never",
               "resume_deactivate=true", "resume_deactivate=activate_first"]
        for wrong in bad:
            code, out, err = self.run_cli("set", wrong)
            self.assertEqual((2, "", []), (code, out, self.files()), wrong)
            self.assertRegex(err, r"Nothing was changed\.\n$", wrong)
        self.run_cli("set", "threshold=-0.5", "cooldown_s=3")
        before = self.path.read_bytes()
        for wrong in bad:  # one bad pair refuses the good ones beside it, before and after
            self.assertEqual(2, self.run_cli("set", "lead_ms=100", wrong, "gate_open=0.6")[0], wrong)
            self.assertEqual((before, ["standby.json"]), (self.path.read_bytes(), self.files()), wrong)
        for argv in ((), ("set",), ("reset",), ("show", "threshold"), ("clear", "threshold")):
            self.assertEqual(2, self.run_cli(*argv)[0], argv)
        self.assertEqual(before, self.path.read_bytes())

    def test_the_message_says_what_would_be_right(self):
        self.assertIn("threshold=0.1 is outside -2 to 0.", self.run_cli("set", "threshold=0.1")[2])
        self.assertIn("tail_every_s=0.5 is outside 0, or 1 to 10.", self.run_cli("set", "tail_every_s=0.5")[2])
        self.assertIn("threshold=low is not a number.", self.run_cli("set", "threshold=low")[2])
        self.assertIn("gate_close (0.35, the app's own) must be below gate_open (0.2).",
                      self.run_cli("set", "gate_open=0.2")[2])
        self.assertIn("gate_close (0.6) must be below gate_open (0.5, the app's own).",
                      self.run_cli("set", "gate_close=0.6")[2])
        self.assertIn("gate_close (0.6) must be below gate_open (0.2).",
                      self.run_cli("set", "gate_open=0.2", "gate_close=0.6")[2])
        self.assertIn("recipe=par_mx is not a recipe the app has (par_mix).", self.run_cli("set", "recipe=par_mx")[2])
        self.assertIn("resume_order=x is not one the app has (activate_first, engine_first).",
                      self.run_cli("set", "resume_order=x")[2])
        self.assertIn("resume_starts=2.5 is not a whole number.", self.run_cli("set", "resume_starts=2.5")[2])
        self.assertIn("resume_starts=7 is outside 1 to 6.", self.run_cli("set", "resume_starts=7")[2])
        unknown = self.run_cli("set", "treshold=-1")[2]
        self.assertIn("There is no treshold.", unknown)
        for key in FULL:
            self.assertIn(key, unknown)

    def test_show_lists_every_key_and_names_what_the_phone_will_not_get(self):
        code, out, _ = self.run_cli("show")
        self.assertEqual((0, []), (code, self.files()))  # looking writes nothing
        self.assertIn(str(self.path), out)
        for key in FULL:
            self.assertRegex(out, r"(?m)^  %s +app default " % key)
        self.path.write_text(json.dumps({"threshold": 5, "gate_open": 0.6, "phrase": "hey"}))
        out = self.run_cli("show")[1]
        self.assertRegex(out, r"(?m)^  gate_open +0\.6 ")
        self.assertRegex(out, r"(?m)^  threshold +app default ")
        self.assertIn("Left out, unknown or outside the limits: phrase, threshold", out)
        self.path.write_text(json.dumps({"gate_open": 0.3, "gate_close": 0.6, "lead_ms": 100}))
        out = self.run_cli("show")[1]
        self.assertRegex(out, r"(?m)^  gate_open +app default .*\n  gate_close +app default ")
        self.assertIn("Left out, unknown or outside the limits: gate_close, gate_open\n"
                      "gate_close (0.6) must be below gate_open (0.3).\n", out)
        self.path.write_text("{")
        self.assertIn("is not a JSON object", self.run_cli("show")[1])

    def test_a_saved_recipe_the_app_no_longer_has(self):
        self.path.write_text(json.dumps({"recipe": "par_mix_hq", "threshold": -0.5}))
        before = self.path.read_bytes()
        self.assertEqual({"threshold": -0.5}, standby.tuning(self.path))
        self.assertIn("Left out, unknown or outside the limits: recipe", self.run_cli("show")[1])
        code, _, err = self.run_cli("set", "lead_ms=100", "recipe=par_mix_hq")
        self.assertEqual((2, before), (code, self.path.read_bytes()))
        self.assertIn("recipe=par_mix_hq is not a recipe the app has (par_mix). Nothing was changed.", err)
        self.assertEqual(0, self.run_cli("set", "lead_ms=100")[0])
        self.assertEqual({"threshold": -0.5, "lead_ms": 100}, json.loads(self.path.read_text()))

    def test_a_failed_write_leaves_the_old_file_and_no_litter(self):
        self.run_cli("set", "threshold=-0.5")
        before = self.path.read_bytes()
        with patch.object(standby.os, "replace", side_effect=OSError("disk full")):
            code, _, err = self.run_cli("set", "threshold=-1")
        self.assertEqual((1, before, ["standby.json"]), (code, self.path.read_bytes(), self.files()))
        self.assertIn("disk full", err)

    def test_the_phone_never_reads_half_a_file(self):
        states = [{"threshold": -0.5}, dict(FULL)]
        standby.save(self.path, states[0])
        done, seen = threading.Event(), []

        def look():
            while not done.is_set():
                seen.append(standby.tuning(self.path))
        reader = threading.Thread(target=look)
        reader.start()
        for n in range(300):
            standby.save(self.path, states[n % 2])
        done.set()
        reader.join()
        self.assertTrue(seen)
        self.assertEqual([], [got for got in seen if got not in states])

    def test_as_a_command(self):
        def run(*argv):
            return subprocess.run([sys.executable, str(BRIDGE / "bridge_standby.py"), *argv], capture_output=True,
                                  text=True, timeout=60,
                                  env={**os.environ, "HOME": str(self.state), "PYTHONDONTWRITEBYTECODE": "1"})
        self.assertEqual(0, run("set", "threshold=-0.5").returncode)
        refused = run("set", "threshold=9")
        self.assertEqual((2, "", {"threshold": -0.5}), (refused.returncode, refused.stdout, standby.tuning(self.path)))
        self.assertIn("-0.5", run("show").stdout)
        self.assertEqual((0, {}), (run("clear").returncode, standby.tuning(self.path)))


if __name__ == "__main__":
    unittest.main()
