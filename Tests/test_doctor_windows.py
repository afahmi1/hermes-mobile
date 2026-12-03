"""The doctor's push check on Windows: the fix it gives points at Install-HermesMobile.ps1 (not install.sh), and a key
other accounts can read (it inherited %LOCALAPPDATA%'s ACL, e.g. a sandbox users group) is reported by name."""
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import _isolation  # noqa: F401

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_doctor  # noqa: E402
from test_doctor_push import SECRET_ID, SECRET_TEAM, make_key  # noqa: E402


class _NtOs:
    """The os module as Windows reports it, for the doctor only (pathlib keeps the real one)."""
    name = "nt"

    def __getattr__(self, attr):
        return getattr(os, attr)


@unittest.skipUnless(shutil.which("openssl"), "needs openssl to make a throwaway key")
class DoctorWindowsPushTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.key = Path(self.tmp.name) / ("AuthKey_%s.p8" % SECRET_ID)
        make_key(self.key)
        self.env = {"HERMES_MOBILE_APNS_KEY_PATH": str(self.key), "HERMES_MOBILE_APNS_KEY_ID": SECRET_ID,
                    "HERMES_MOBILE_APNS_TEAM_ID": SECRET_TEAM}
        patcher = mock.patch.object(bridge_doctor, "os", _NtOs())
        patcher.start()
        self.addCleanup(patcher.stop)

    def tearDown(self):
        self.tmp.cleanup()

    def test_opted_out_points_at_the_windows_installer(self):
        status, _, fix = bridge_doctor.push_check(env={"HERMES_MOBILE_PUSH_RELAY": "off"}, service={})
        self.assertEqual(status, bridge_doctor.WARN)
        self.assertIn("Install-HermesMobile.ps1 -ApnsKeyPath", fix)
        self.assertNotIn("install.sh", fix)

    def test_half_configured_points_at_the_windows_installer(self):
        env = dict(self.env)
        del env["HERMES_MOBILE_APNS_TEAM_ID"]
        status, _, fix = bridge_doctor.push_check(env=env, service={})
        self.assertEqual(status, bridge_doctor.FAIL)
        self.assertIn("Install-HermesMobile.ps1", fix)

    def test_key_other_accounts_can_read_is_a_warning_naming_them(self):
        status, detail, fix = bridge_doctor.push_check(env=self.env, service={},
                                                       readers=lambda key: ["MOTHERSHIP\\CodexSandboxUsers"])
        self.assertEqual(status, bridge_doctor.WARN)
        self.assertIn("MOTHERSHIP\\CodexSandboxUsers", detail)
        self.assertIn("hermes\\mobile\\apns", fix)
        self.assertNotIn(SECRET_ID, detail + fix)

    def test_private_key_is_ok(self):
        status, _, _ = bridge_doctor.push_check(env=self.env, service={}, readers=lambda key: [])
        self.assertEqual(status, bridge_doctor.OK)

    def test_unreadable_acl_is_not_reported_as_a_problem(self):
        def boom(key):
            raise OSError("access denied")
        self.assertEqual(bridge_doctor.push_check(env=self.env, service={}, readers=boom)[0], bridge_doctor.OK)

    def test_test_server_fix_is_a_windows_command(self):
        env = {**self.env, "HERMES_MOBILE_APNS_HOST": "https://localhost:1"}
        status, _, fix = bridge_doctor.push_check(env=env, service={}, readers=lambda key: [])
        self.assertEqual(status, bridge_doctor.WARN)
        self.assertIn("SetEnvironmentVariable('HERMES_MOBILE_APNS_HOST'", fix)


if __name__ == "__main__":
    unittest.main()
