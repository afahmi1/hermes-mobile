"""A notification's bot name comes from the cached fleet list, never from rebuilding the whole bot list.

The push hook used to call bots() for one label, which reads every profile's config, fallbacks and skill catalog.
Synthetic HERMES_HOME, no network, no live bridge."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import importlib
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

BRIDGE_DIR = Path(__file__).resolve().parents[1] / "Bridge"
sys.path.insert(0, str(BRIDGE_DIR))


def setUpModule():
    global bridge
    home = Path(tempfile.mkdtemp(prefix="bridge-title-")).resolve()
    with patch.dict(os.environ, HERMES_HOME=str(home)):
        bridge = importlib.import_module("hermes_mobile_bridge")


class PushTitle(unittest.TestCase):
    def test_title_matches_the_bot_list_without_building_it(self):
        meta = {"scribe": ("Quill", "Writes things down.")}
        with patch.object(bridge, "bots", side_effect=AssertionError("bots() is too slow for the push path")), \
                patch.object(bridge, "profile_ids", return_value=["default", "scribe", "captains-log", "archived"]), \
                patch.object(bridge, "archived_live_bots", return_value={"archived"}), \
                patch.object(bridge, "fleet_meta", return_value=(meta, "Prometheus")):
            self.assertEqual("Prometheus", bridge._bot_title("default"))
            self.assertEqual("Quill", bridge._bot_title("scribe"))
            self.assertEqual("Captain's Log", bridge._bot_title("captains-log"))
            # Not listed in the bot list: the id itself, as before.
            self.assertEqual("archived", bridge._bot_title("archived"))
            self.assertEqual("gone", bridge._bot_title("gone"))

    def test_bot_list_and_title_share_one_naming_rule(self):
        meta = {"scribe": ("Quill", "Writes things down.")}
        for pid in ("default", "scribe", "captains-log"):
            with patch.object(bridge, "profile_ids", return_value=[pid]), \
                    patch.object(bridge, "archived_live_bots", return_value=set()), \
                    patch.object(bridge, "fleet_meta", return_value=(meta, "Prometheus")):
                listed = {b["id"]: b["name"] for b in bridge.bots()}
                self.assertEqual(listed[pid], bridge._bot_title(pid))


if __name__ == "__main__":
    unittest.main()
