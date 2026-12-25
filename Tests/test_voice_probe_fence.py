"""The drafts probe's scripted lean model (Tests/voice_draft_bridge.py) can never reach the installed bridge, and neither
can the scratch bridge of the Standby probe (Tests/standby_bridge.py), which starts behind the same fences.

It lives in Tests/, which Bridge/install.sh never copies; Bridge/ code never names it or its variable; with the variable
set, the bridge still builds the real lean model; and the launcher refuses to start without its fences.
"""
import _isolation  # noqa: F401
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "Bridge"))

import bridge_lane as lane  # noqa: E402

VARIABLE = "HERMES_MOBILE_TEST_LANE_MODEL"
LAUNCHERS = [ROOT / "Tests" / name for name in ("voice_draft_bridge.py", "standby_bridge.py")]


class ScriptedLaneModelFence(unittest.TestCase):
    def test_install_copies_only_the_bridge_folder(self):
        script = (ROOT / "Bridge" / "install.sh").read_text()
        self.assertIn('HERE="$(cd "$(dirname "$0")" && pwd)"', script)  # Bridge/, where install.sh lives
        self.assertIn('SRC="$HERE"', script)
        copies = re.findall(r'(?m)^\s*(?:rsync|cp|rm -rf "\$REL/Bridge" && cp)\b.*$', script)
        release = [line for line in copies if "$REL" in line]
        self.assertTrue(release, copies)
        for line in release:
            self.assertIn('"$SRC', line)
            self.assertNotIn("Tests", line)

    def test_no_bridge_file_names_the_scripted_model(self):
        for path in (ROOT / "Bridge").rglob("*"):
            if path.is_file() and path.suffix in (".py", ".sh", ".plist", ".json", ".txt", ""):
                text = path.read_text(errors="replace")
                for name in (VARIABLE, "voice_draft_bridge", "ScriptedLaneModel", "standby_bridge"):
                    self.assertNotIn(name, text, path)

    def test_with_the_variable_set_the_bridge_still_builds_the_real_model(self):
        env = {lane.MODE_ENV: "on", lane.PROVIDER_ENV: "anthropic", lane.MODEL_ENV: "claude-x", VARIABLE: "first_ms=1"}
        with patch.dict(os.environ, env), patch.object(lane, "_MODELS", {}):
            self.assertIs(lane.MODEL_FACTORY, lane.HermesLaneModel)
            model = lane.lane_model(lane.settings())
            self.assertIsInstance(model, lane.HermesLaneModel)
            self.assertFalse(model.ready())  # nothing was resolved or warmed here
        self.assertNotIn("voice_draft_bridge", sys.modules)

    def run_launcher(self, launcher, **env):
        with tempfile.TemporaryDirectory() as run:
            base = {"PATH": "/usr/bin:/bin", "HOME": run, "HERMES_HOME": run, "HERMES_MOBILE_STATE_DIR": run,
                    "TMPDIR": run, "HERMES_INSTALL_STATE_DIR": run, "HERMES_DISABLE_LAZY_INSTALLS": "1"}
            base.update(env)
            done = subprocess.run([sys.executable, "-I", str(launcher), run, "chat"], env=base, capture_output=True,
                                  text=True, timeout=30)
            self.assertFalse((Path(run) / "bridge.ready.json").exists())
            self.assertFalse((Path(run) / "events.jsonl").exists())
            return done

    def test_the_launcher_refuses_without_its_variable(self):
        for launcher in LAUNCHERS:
            with self.subTest(launcher.name):
                done = self.run_launcher(launcher, HM_PROBE_SCRATCH=tempfile.gettempdir() + "/cache/scratch")
                self.assertEqual(done.returncode, 1)
                self.assertIn(VARIABLE, done.stderr)

    def test_the_launcher_refuses_paths_outside_the_scratch_root(self):
        with tempfile.TemporaryDirectory() as other:
            scratch = Path(other) / "cache" / "scratch"
            scratch.mkdir(parents=True)
            for launcher in LAUNCHERS:
                with self.subTest(launcher.name):
                    done = self.run_launcher(launcher, HM_PROBE_SCRATCH=str(scratch), **{VARIABLE: "first_ms=1"})
                    self.assertEqual(done.returncode, 1)
                    self.assertIn("must be inside", done.stderr)


if __name__ == "__main__":
    unittest.main()
