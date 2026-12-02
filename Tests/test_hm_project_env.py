import os
import sys
import unittest
from pathlib import Path

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "Bridge"))
import hm_project  # noqa: E402


class StateDir(unittest.TestCase):
    """The bridge has one state dir for every bot, so the command must find it from any bot's chat."""

    def test_explicit_state_dir_wins(self):
        env = {"HERMES_MOBILE_STATE_DIR": "/tmp/s", "HERMES_HOME": "/u/.hermes/profiles/palace"}
        self.assertEqual(hm_project._state_dir(env, {"HERMES_MOBILE_STATE_DIR": "/srv/m"}), Path("/tmp/s"))

    def test_service_state_dir_is_next(self):
        env = {"HERMES_HOME": "/u/.hermes/profiles/palace"}
        self.assertEqual(hm_project._state_dir(env, {"HERMES_MOBILE_STATE_DIR": "/srv/m"}), Path("/srv/m"))

    def test_main_bot_home(self):
        self.assertEqual(hm_project._state_dir({"HERMES_HOME": "/u/.hermes"}, {}), Path("/u/.hermes/mobile"))

    def test_other_bot_home_resolves_to_the_root(self):
        for home in ("/u/.hermes/profiles/palace", "/u/.hermes/profiles/3d-printing/"):
            with self.subTest(home=home):
                self.assertEqual(hm_project._state_dir({"HERMES_HOME": home}, {}), Path("/u/.hermes/mobile"))

    def test_service_home_when_the_chat_has_none(self):
        self.assertEqual(hm_project._state_dir({}, {"HERMES_HOME": "/srv/.hermes"}), Path("/srv/.hermes/mobile"))


class CurrentChat(unittest.TestCase):
    def test_default_home(self):
        self.assertEqual(hm_project.current_chat({"HERMES_SESSION_ID": "local-abc", "HERMES_HOME": "/u/.hermes"}),
                         ("default", "local-abc"))

    def test_profile_home(self):
        env = {"HERMES_SESSION_ID": "s1", "HERMES_HOME": "/u/.hermes/profiles/3d-printing/"}
        self.assertEqual(hm_project.current_chat(env), ("3d-printing", "s1"))

    def test_explicit_profile_wins(self):
        env = {"HERMES_SESSION_ID": "s1", "HERMES_SESSION_PROFILE": "career", "HERMES_HOME": "/u/.hermes"}
        self.assertEqual(hm_project.current_chat(env), ("career", "s1"))

    def test_no_session(self):
        self.assertEqual(hm_project.current_chat({}), ("default", None))

    def test_create_without_chat_errors(self):
        old = dict(os.environ)
        try:
            os.environ.pop("HERMES_SESSION_ID", None)
            with self.assertRaises(SystemExit):
                hm_project.main(["create"])
        finally:
            os.environ.clear(); os.environ.update(old)


if __name__ == "__main__":
    unittest.main()
