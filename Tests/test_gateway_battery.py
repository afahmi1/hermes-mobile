import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_battery as battery


class BatteryTests(unittest.TestCase):
    def test_mac(self):
        for supply, line, state, minutes in [
            ("Battery", "discharging; 0:29 remaining", "onBattery", 29),
            ("AC", "charging; 1:02 remaining", "charging", 62),
            ("AC", "charged; 0:00 remaining", "charged", 0),
            ("AC", "AC attached; not charging", "pluggedIn", None),
            ("Battery", "discharging; (no estimate)", "onBattery", None),
        ]:
            with self.subTest(line=line):
                raw = f"Now drawing from '{supply} Power'\n -InternalBattery-0 (id=35717219) 28%; {line} present: true"
                value = battery.parse_mac(raw, " powermode 2", ' | "CycleCount" = 428\n | "MaxCapacity" = 100')
                self.assertEqual((value["state"], value.get("minutes")), (state, minutes))
                self.assertEqual([value[k] for k in ("percent", "powermode", "cycles", "health")], [28, 2, 428, 100])
        self.assertIsNone(battery.parse_mac("Now drawing from 'AC Power'", "", ""))
        self.assertIsNone(battery.parse_mac("1000%; discharging; 1:00 remaining", "", ""))

    def test_windows(self):
        raw = json.dumps(dict(BatteryStatus=1, EstimatedChargeRemaining=28, EstimatedRunTime=29))
        self.assertEqual(battery.parse_windows(raw), dict(percent=28, state="onBattery", minutes=29))
        self.assertIsNone(battery.parse_windows(""))
        self.assertIsNone(battery.parse_windows(json.dumps(dict(BatteryStatus=[], EstimatedChargeRemaining=28))))
        self.assertIsNone(battery.parse_windows(json.dumps(dict(BatteryStatus=1, EstimatedChargeRemaining=True))))
