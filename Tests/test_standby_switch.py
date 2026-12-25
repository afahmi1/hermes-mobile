"""Standby's switch (docs/voice/STANDBY.md, section 9): the flag in the bridge's state folder, the command that turns it
on and off, and what `show` says about it. What a running bridge does with it is in test_standby_http.py."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import os
import stat
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

from test_standby_tuning import BRIDGE, Tuning

import bridge_standby as standby

SETTING = "HERMES_MOBILE_STANDBY"
BY_FLAG, BY_SETTING = "the flag ", SETTING + "=1 in the bridge's environment"


class Switch(Tuning):
    def setUp(self):
        super().setUp()
        os.environ.pop(SETTING, None)  # back at the end of the test, with the rest of Tuning's environment
        self.flag = self.state / "standby.on"

    def on(self):
        return standby.enabled(self.state)

    def said(self, *argv):
        """The command's line about the switch: its first one, and all that `on` and `off` say."""
        code, out, err = self.run_cli(*argv)
        self.assertEqual((0, ""), (code, err), argv)
        line, *rest = out.splitlines()
        self.assertEqual(argv[0] in ("on", "off"), not rest, argv)
        return line

    def test_on_makes_the_flag_and_off_removes_it(self):
        self.assertFalse(self.on())
        for _ in range(2):  # doing it again is no error
            self.said("on")
            self.assertEqual((True, ["standby.on"]), (self.on(), self.files()))
            self.assertEqual(0o600, stat.S_IMODE(self.flag.stat().st_mode))
            self.flag.chmod(0o644)
        for _ in range(2):
            self.said("off")
            self.assertEqual((False, []), (self.on(), self.files()))

    def test_it_makes_the_state_folder_when_there_is_none(self):
        self.state.rmdir()
        self.assertFalse(self.on())
        self.said("off")
        self.assertFalse(self.state.exists())
        self.said("on")
        self.assertEqual((True, 0o700), (self.on(), stat.S_IMODE(self.state.stat().st_mode)))

    def test_the_flag_and_the_tuning_leave_each_other_alone(self):
        self.run_cli("set", "threshold=-0.5")
        tuned = self.path.read_bytes()
        self.said("on")
        flag = self.flag.read_bytes()
        self.assertEqual(tuned, self.path.read_bytes())
        for argv in (("clear",), ("set", "threshold=-0.5"), ("set", "threshold=9"), ("show",)):
            self.run_cli(*argv)
            self.assertEqual((True, flag), (self.on(), self.flag.read_bytes()), argv)
        self.said("off")
        self.assertEqual((tuned, ["standby.json"]), (self.path.read_bytes(), self.files()))

    def test_either_of_the_two_is_enough(self):
        for value in (None, "0", "", "true", "on", " 1", "11", "1"):
            for flag in (False, True):
                os.environ.pop(SETTING, None)
                if value is not None:
                    os.environ[SETTING] = value
                self.run_cli("on" if flag else "off")
                self.assertEqual(flag or value == "1", self.on(), (value, flag))

    def test_show_says_which_of_the_two_made_it_so(self):
        for command in ("show", "off"):
            self.assertEqual("Standby is off.", self.said(command))
        for command in ("on", "show"):
            self.assertEqual("Standby is on: %s%s." % (BY_FLAG, self.flag), self.said(command))
        os.environ[SETTING] = "1"
        both = self.said("show")
        self.assertIn("Standby is on: %s%s and %s" % (BY_FLAG, self.flag, BY_SETTING), both)
        for command in ("off", "show"):  # `off` cannot take the setting away, and says so
            said = self.said(command)
            self.assertIn("Standby is on: " + BY_SETTING, said)
            self.assertIn(SETTING + "= Bridge/install.sh", said)
            self.assertNotIn(BY_FLAG, said)
        os.environ[SETTING] = "0"
        self.assertEqual("Standby is off.", self.said("show"))
        for key in standby.KEYS:  # the tuning is still there
            self.assertRegex(self.run_cli("show")[1], r"(?m)^  %s +app default " % key)

    def test_the_setting_is_read_where_the_bridge_reads_it(self):
        """A shell is not the service: what counts is the environment of the bridge that uses this folder."""
        for mine, service, state, on in (
                (None, {SETTING: "1"}, self.state, True), ("1", {"HERMES_MOBILE_PORT": "9131"}, self.state, False),
                ("0", {SETTING: "1"}, self.state, True), ("1", {}, self.state, True), (None, {}, self.state, False),
                ("1", {SETTING: "0"}, "/another/bridge", True), (None, {SETTING: "1"}, "/another/bridge", False)):
            os.environ.pop(SETTING, None)
            if mine is not None:
                os.environ[SETTING] = mine
            installed = {**service, "HERMES_MOBILE_STATE_DIR": str(state)} if service else {}
            for named in (True, False):  # the folder: named in this shell, or found through the service
                if named or state == self.state and service:
                    with self.subTest(mine=mine, service=service, state=state, named=named), \
                            patch("hm_project._service_env", return_value=installed), \
                            patch.dict(os.environ, HERMES_MOBILE_STATE_DIR=str(self.state) if named else ""):
                        self.assertEqual(BY_SETTING in self.said("show"), on)

    def test_a_failed_write_leaves_no_flag_and_no_litter(self):
        self.run_cli("set", "threshold=-0.5")
        with patch.object(standby.os, "replace", side_effect=OSError("disk full")):
            code, out, err = self.run_cli("on")
        self.assertEqual((1, "", False, ["standby.json"]), (code, out, self.on(), self.files()))
        self.assertRegex(err, r"^Couldn't write .*standby\.on: disk full\. Nothing was changed\.\n$")

    def test_a_flag_that_stays_is_not_called_gone(self):
        self.said("on")
        self.state.chmod(0o500)
        self.addCleanup(self.state.chmod, 0o700)
        code, out, err = self.run_cli("off")
        self.assertEqual((1, "", True), (code, out, self.on()))
        self.assertRegex(err, r"^Couldn't remove .*standby\.on: .*\. Nothing was changed\.\n$")

    def test_only_a_file_of_that_name_counts(self):
        for name in ("standby.on.x7f2", "standby", "standby.off", "standby.json"):
            (self.state / name).write_text("{}")
        self.assertFalse(self.on())
        self.flag.mkdir()
        self.assertFalse(self.on())

    def test_as_a_command(self):
        def run(*argv):
            env = {**os.environ, "HOME": str(self.state), "PYTHONDONTWRITEBYTECODE": "1"}
            return subprocess.run([sys.executable, str(BRIDGE / "bridge_standby.py"), *argv], capture_output=True,
                                  text=True, timeout=60, env=env)
        for command, on in (("on", True), ("off", False)):
            done = run(command)
            self.assertEqual((0, "", on), (done.returncode, done.stderr, self.on()), command)
            self.assertIn("Standby is on: " if on else "Standby is off.", done.stdout)
        self.assertEqual(2, run("on", "now").returncode)
        self.assertEqual([], self.files())


if __name__ == "__main__":
    unittest.main()
