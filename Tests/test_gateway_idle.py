"""gateway_idle decides when an updater may swap the bridge: the live gateway's count wins over a stale state file, a
missing or stopped gateway is idle, an unreadable file is busy, and a wait always ends with a reason."""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import _isolation  # noqa: F401

BRIDGE = Path(__file__).resolve().parents[1] / "Bridge"
sys.path.insert(0, str(BRIDGE))
import gateway_idle  # noqa: E402


def state(**kw):
    base = {"pid": 4242, "gateway_state": "running", "active_agents": 0, "active_work": None,
            "platforms": {"api_server": {"metrics": {"active_runs": 0}}}}
    base.update(kw)
    return base


class Clock:
    def __init__(self):
        self.t = 0.0

    def __call__(self):
        return self.t

    def sleep(self, s):
        self.t += s


class GatewayIdleTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, data):
        (self.home / "gateway_state.json").write_text(data if isinstance(data, str) else json.dumps(data))

    def no_live(self, *a):
        return None

    def test_live_zero_beats_a_stuck_state_file(self):
        # What Mothership showed: the file said 1 for days, the running gateway counted 0.
        self.write(state(active_agents=1))
        r = gateway_idle.sample(self.home, query=lambda *a: {"active_agents": 0, "active_work": []})
        self.assertEqual((r["busy"], r["source"], r["stale_file"]), (0, "live", True))

    def test_live_work_is_busy_and_named(self):
        self.write(state(active_agents=0))
        units = [{"kind": "chat"}, {"kind": "chat"}, {"kind": "cron"}]
        r = gateway_idle.sample(self.home, query=lambda *a: {"active_agents": 3, "active_work": units})
        self.assertEqual(r["busy"], 3)
        self.assertEqual(r["work"], "2 chat, 1 cron")
        self.assertFalse(r["stale_file"])

    def test_live_query_that_raises_falls_back_to_the_file(self):
        def boom(*a):
            raise ImportError("old Hermes")
        self.write(state(active_agents=2, active_work=[{"kind": "chat"}]))
        r = gateway_idle.sample(self.home, query=boom, alive=lambda pid: True)
        self.assertEqual((r["busy"], r["source"], r["looks_stuck"]), (2, "state-file", False))

    def test_file_count_with_nothing_listed_and_no_api_runs_looks_stuck(self):
        self.write(state(active_agents=1))
        r = gateway_idle.sample(self.home, query=self.no_live, alive=lambda pid: True)
        self.assertEqual(r["busy"], 1)
        self.assertTrue(r["looks_stuck"])

    def test_no_state_file_or_dead_gateway_is_idle(self):
        self.assertEqual(gateway_idle.sample(self.home, query=self.no_live)["source"], "no-gateway")
        self.write(state(active_agents=1))
        r = gateway_idle.sample(self.home, query=self.no_live, alive=lambda pid: False)
        self.assertEqual((r["busy"], r["source"]), (0, "not-running"))
        self.write(state(active_agents=1, gateway_state="stopped"))
        self.assertEqual(gateway_idle.sample(self.home, query=self.no_live, alive=lambda pid: True)["busy"], 0)

    def test_unreadable_state_counts_as_busy(self):
        self.write("{half a json")
        self.assertEqual(gateway_idle.sample(self.home, query=self.no_live)["busy"], 1)

    def test_wait_needs_three_idle_readings_in_a_row(self):
        readings = iter([0, 1, 0, 0, 0])
        clock, lines = Clock(), []
        idle, last = gateway_idle.wait_idle(
            self.home, 10, query=lambda *a: {"active_agents": next(readings), "active_work": []},
            clock=clock, sleep=clock.sleep, say=lines.append)
        self.assertTrue(idle)
        self.assertEqual(clock.t, 40.0)  # five readings, ten seconds apart
        self.assertTrue(any(line.startswith("still busy: 1") for line in lines))
        self.assertEqual(lines[-1], "Hermes is idle (live)")

    def test_zero_minutes_still_checks_instead_of_failing_at_once(self):
        # The old updater logged "never went idle" without reading anything when given -WaitMinutes 0.
        clock = Clock()
        idle, _ = gateway_idle.wait_idle(self.home, 0, query=lambda *a: {"active_agents": 0},
                                         clock=clock, sleep=clock.sleep, say=lambda line: None)
        self.assertTrue(idle)

    def test_bounded_wait_on_a_stuck_file_ends_with_the_restart_advice(self):
        self.write(state(active_agents=1))
        clock, lines = Clock(), []
        idle, _ = gateway_idle.wait_idle(self.home, 30, query=self.no_live, alive=lambda pid: True,
                                         clock=clock, sleep=clock.sleep, say=lines.append)
        self.assertFalse(idle)
        self.assertLessEqual(clock.t, 30 * 60 + 10)
        self.assertIn("looks stuck", lines[-1])
        self.assertIn("hermes gateway restart", lines[-1])
        # Progress every five minutes, not a line per reading.
        self.assertLess(len([line for line in lines if line.startswith("still busy")]), 10)

    def test_bounded_wait_on_real_work_does_not_call_it_stuck(self):
        clock, lines = Clock(), []
        idle, _ = gateway_idle.wait_idle(
            self.home, 1, query=lambda *a: {"active_agents": 1, "active_work": [{"kind": "chat"}]},
            clock=clock, sleep=clock.sleep, say=lines.append)
        self.assertFalse(idle)
        self.assertNotIn("stuck", lines[-1])
        self.assertIn("1 chat", lines[-1])

    def test_command_line_without_a_gateway_reports_idle(self):
        # Runs the real script the way Start-HermesMobile.ps1 -Service Idle does, against an empty home.
        out = subprocess.run([sys.executable, str(BRIDGE / "gateway_idle.py"), "--home", str(self.home),
                              "--once", "--json"], capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertEqual(json.loads(out.stdout.strip().splitlines()[-1])["busy"], 0)


if __name__ == "__main__":
    unittest.main()
