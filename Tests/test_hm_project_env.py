import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "Bridge"))
import hm_project  # noqa: E402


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
