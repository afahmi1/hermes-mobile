"""Tools/testflight/ship.sh: config parsing, build numbers, the version train and the API-key path.

Offline: a fake `asc` on PATH answers with canned JSON, and the only key is a throwaway EC key made here.
Run: python3 -m unittest Tests.test_testflight_ship (or discover with -p 'test_*.py').
"""
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / "Tools" / "testflight"
LIBS = ". lib/common.sh; . lib/buildnum.sh; . lib/build.sh; . lib/asc.sh; . lib/check.sh"

FAKE_ASC = r"""#!/bin/bash
# Records argv and the key settings it was given, then answers like asc would.
printf '%s\n' "$*" >> "$FAKE_ASC_LOG"
printf 'env %s|%s|%s\n' "${ASC_KEY_ID:-}" "${ASC_PRIVATE_KEY_PATH:-}" "${ASC_BYPASS_KEYCHAIN:-}" >> "$FAKE_ASC_LOG"
case "$1 $2" in
  "apps list") echo '{"data":[{"type":"apps","id":"6700000001","attributes":{"bundleId":"local.test.app"}}]}' ;;
  "versions list") echo '{"data":[{"type":"appStoreVersions","id":"V1","attributes":{"versionString":"1.0.0","appVersionState":"READY_FOR_DISTRIBUTION"}},
    {"type":"appStoreVersions","id":"V2","attributes":{"versionString":"1.1.0","appVersionState":"WAITING_FOR_REVIEW"}}]}' ;;
  "builds next-build-number") echo '{"latestObservedBuildNumber":"92005","nextBuildNumber":"92006"}' ;;
  "bundle-ids list") case "$4" in  # --identifier ID: the .widgets App ID is not registered
      local.test.app) rid=B1 ;; local.test.app.share) rid=B2 ;; local.test.app.notification) rid=B3 ;; *) rid= ;; esac
    if [ -n "$rid" ]; then printf '{"data":[{"type":"bundleIds","id":"%s","attributes":{"identifier":"%s","seedId":"TEAM987654"}}]}\n' "$rid" "$4"
    else echo '{"data":[]}'; fi ;;
  "bundle-ids capabilities") case "$5" in  # list --bundle RID
      B1) echo '{"data":[{"type":"bundleIdCapabilities","id":"B1_P","attributes":{"capabilityType":"PUSH_NOTIFICATIONS"}},
            {"type":"bundleIdCapabilities","id":"B1_G","attributes":{"capabilityType":"APP_GROUPS"}}]}' ;;
      B2) echo '{"data":[{"type":"bundleIdCapabilities","id":"B2_G","attributes":{"capabilityType":"APP_GROUPS"}}]}' ;;
      *) echo '{"data":[]}' ;;
    esac ;;
  "builds wait") n=$(( $(cat "$FAKE_ASC_LOG.waits" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FAKE_ASC_LOG.waits"
    if [ "$n" -le "${FAKE_WAIT_FAILS:-0}" ]; then echo "build not found" >&2; exit 1; fi
    echo '{"data":{"type":"builds","id":"BLD1","attributes":{"processingState":"VALID"}}}' ;;
  "version "*) echo "7.18.3" ;;
  *) echo '{"data":[]}' ;;
esac
"""


def bash(script, env=None, cwd=TOOL):
    full = dict(os.environ, **(env or {}))
    return subprocess.run(["/bin/bash", "-c", "set -euo pipefail; " + script], cwd=cwd, env=full,
                          capture_output=True, text=True, timeout=120)


class Scratch(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="hmtf-test-"))
        self.cfg = self.tmp / "config"
        self.cfg.mkdir(mode=0o700)
        self.env = {"HM_TESTFLIGHT_CONFIG_DIR": str(self.cfg), "HM_TESTFLIGHT_SCRATCH": str(self.tmp / "work"),
                    "HM_TESTFLIGHT_REPO": str(ROOT), "REPO": str(ROOT)}

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def write_config(self, text):
        path = self.cfg / "config.env"
        path.write_text(text)
        path.chmod(0o600)
        return path


class ConfigTests(Scratch):
    def test_values_are_read_literally(self):
        self.write_config("# comment\n\nDEFAULT_PROFILE=own\n  ZAYD_KEY_ID = ABC123DEFG \nZAYD_GROUP=\"Core team\"\n"
                          "ZAYD_KEY_PATH=~/keys/AuthKey_X.p8\nZAYD_ISSUER_ID='$(touch pwned)'\nNOT_A_SETTING=1\n"
                          "bad-key=1\nOWN_RELAY_HOST=\nOWN_TEAM_ID=TEAM987654\nOWN_BUNDLE_ID=local.test.app\n")
        out = bash(LIBS + "; cfg_load; profile_load zayd; printf '%s\\n' \"$P_KEY_ID\" \"$P_GROUP\" \"$P_KEY_PATH\" "
                   "\"$P_ISSUER_ID\" \"$P_RELAY_HOST\" \"$P_TEAM_ID\"; profile_load own; printf '[%s]\\n' \"$P_RELAY_HOST\"; "
                   "cfg DEFAULT_PROFILE zayd", self.env)
        self.assertEqual(out.returncode, 0, out.stderr)
        lines = out.stdout.splitlines()
        self.assertEqual(lines[:6], ["ABC123DEFG", "Core team", os.path.expanduser("~/keys/AuthKey_X.p8"),
                                     "$(touch pwned)", "keep", "9H224CYHBX"])
        self.assertEqual(lines[6:], ["[]", "own"])
        self.assertFalse((TOOL / "pwned").exists())
        self.assertIn("unknown setting NOT_A_SETTING", out.stderr)
        self.assertIn("ignored setting 'bad-key'", out.stderr)

    def test_key_path_defaults_to_the_key_folder(self):
        self.write_config("OWN_KEY_ID=KEYID12345\nOWN_TEAM_ID=TEAM987654\nOWN_BUNDLE_ID=local.test.app\n")
        out = bash(LIBS + "; cfg_load; profile_load own; echo \"$P_KEY_PATH\"", self.env)
        self.assertEqual(out.stdout.strip(), os.path.expanduser("~/.appstoreconnect/private_keys/AuthKey_KEYID12345.p8"))

    def test_zayd_team_matches_the_relay(self):
        relay = (ROOT / "Relay" / "wrangler.jsonc").read_text()
        match = re.search(r'"APPLE_TEAM":\s*"([A-Z0-9]{10})"', relay)
        assert match is not None, "Relay/wrangler.jsonc has no APPLE_TEAM"
        team = match.group(1)
        out = bash(LIBS + "; echo $HMTF_ZAYD_TEAM", self.env)
        self.assertEqual(out.stdout.strip(), team)


class BuildNumberTests(Scratch):
    def choose(self, *args):
        out = bash(LIBS + "; bn_choose " + " ".join("'%s'" % a for a in args), self.env)
        return out.stdout if out.returncode == 0 else None

    def test_shared_goes_above_everything_used(self):
        self.assertEqual(self.choose("shared", "92", "92", "", ""), "93")
        self.assertEqual(self.choose("shared", "92", "92", "95", ""), "96")
        self.assertEqual(self.choose("shared", "92", "94", "93", "97"), "98")
        self.assertIsNone(self.choose("shared", "92", "", "", ""))

    def test_independent_needs_no_commit_and_keeps_rising(self):
        self.assertEqual(self.choose("independent", "92", "", "", ""), "92001")
        self.assertEqual(self.choose("independent", "92", "", "92001", ""), "92002")
        self.assertEqual(self.choose("independent", "93", "", "92007", "92008"), "93001")
        self.assertEqual(self.choose("independent", "92", "", "", "93004"), "93005")
        self.assertIsNone(self.choose("independent", "", "", "", ""))

    def test_numbers_suit_the_app_and_app_store_connect(self):
        """Changelog.currentBuild is Int(CFBundleVersion): a plain integer. What's New must still find the newest list."""
        source = (ROOT / "App" / "Sources" / "Changelog.swift").read_text()
        self.assertIn('Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion")', source)
        builds = [int(b) for b in re.findall(r"WhatsNewRelease\(build: (\d+)", source)]
        newest = max(builds)
        for number in (self.choose("shared", "92", str(newest), "", ""), self.choose("independent", str(newest), "", "", "")):
            assert number is not None
            self.assertRegex(number, r"^[1-9][0-9]{0,17}$")  # Int() parses it; one CFBundleVersion integer
            shown = max(b for b in builds if b <= int(number))  # Changelog.release(forBuild:)
            self.assertEqual(shown, newest)
            self.assertTrue(self.bridge_diagnostics()._TEXT.fullmatch(number))  # scroll reports carry the build

    @staticmethod
    def bridge_diagnostics():
        """Bridge/bridge_diagnostics.py validates the "build" a scroll report sends; load it by path."""
        import importlib.util
        spec = importlib.util.spec_from_file_location("hmtf_bridge_diagnostics", ROOT / "Bridge" / "bridge_diagnostics.py")
        assert spec is not None and spec.loader is not None
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def test_repo_floor_counts_tips_and_tags(self):
        repo = self.tmp / "repo"
        (repo / "App" / "Config").mkdir(parents=True)
        git = lambda *a: subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True, text=True).stdout
        git("init", "-q")
        git("config", "user.email", "t@example.com"); git("config", "user.name", "t")
        for n, ref in ((92, "refs/remotes/origin/main"), (95, "refs/remotes/origin/zayd/build-95"),
                       (99, "refs/remotes/origin/feature")):
            (repo / "App" / "Config" / "Base.xcconfig").write_text("MARKETING_VERSION = 1.1.0\nCURRENT_PROJECT_VERSION = %d\n" % n)
            git("add", "-A"); git("commit", "-qm", str(n))
            git("update-ref", ref, "HEAD")
        git("tag", "build-96", "refs/remotes/origin/main")
        git("tag", "build-x", "refs/remotes/origin/main")
        env = dict(self.env, REPO=str(repo))
        out = bash(LIBS + "; bn_repo_max refs/remotes/origin/main; echo; xcconfig_at refs/remotes/origin/main MARKETING_VERSION", env)
        self.assertEqual(out.stdout.split(), ["96", "1.1.0"])  # origin/feature (99) is not a zayd/* tip


class TrainTests(Scratch):
    def verdict(self, version, rows):
        out = bash(LIBS + "; printf '%s' \"$ROWS\" | train_verdict " + version, dict(self.env, ROWS=rows))
        return out.stdout.strip()

    def test_train_closes_after_approval(self):
        rows = "1.0.4\tREADY_FOR_DISTRIBUTION\n1.1.0\tWAITING_FOR_REVIEW\n"
        self.assertEqual(self.verdict("1.1.0", rows), "open WAITING_FOR_REVIEW")
        self.assertEqual(self.verdict("1.0.4", rows), "closed 1.0.4")
        self.assertEqual(self.verdict("1.1.1", rows), "new")
        self.assertEqual(self.verdict("1.1.0", rows.replace("WAITING_FOR_REVIEW", "PENDING_DEVELOPER_RELEASE")), "closed 1.1.0")
        self.assertEqual(self.verdict("1.0.10", "1.0.9\tREADY_FOR_SALE\n"), "new")


class KeyPathTests(Scratch):
    """The API-key path with a throwaway EC key: never on a command line, never printed, file mode enforced."""

    def setUp(self):
        super().setUp()
        self.key = self.tmp / "keys" / "AuthKey_TESTKEY123.p8"
        self.key.parent.mkdir(mode=0o700)
        pem = subprocess.run("openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt",
                             shell=True, check=True, capture_output=True, text=True).stdout
        self.key.write_text(pem)
        self.key.chmod(0o600)
        self.secret_line = pem.splitlines()[1]
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "asc").write_text(FAKE_ASC)
        (bin_dir / "asc").chmod(0o755)
        self.log = self.tmp / "asc.log"
        self.env.update(PATH="%s:%s" % (bin_dir, os.environ["PATH"]), FAKE_ASC_LOG=str(self.log))
        self.config_text = ("OWN_TEAM_ID=TEAM987654\nOWN_BUNDLE_ID=local.test.app\nOWN_KEY_ID=TESTKEY123\n"
                            "OWN_ISSUER_ID=00000000-1111-2222-3333-444444444444\nOWN_KEY_PATH=%s\n"
                            "OWN_TESTER_EMAIL=t@example.com\n" % self.key)
        self.write_config(self.config_text)

    def test_dry_run_uses_the_key_by_path_only(self):
        out = subprocess.run([str(TOOL / "ship.sh"), "ship", "--dry-run", "--profile", "own", "origin/main"],
                             env=dict(os.environ, **self.env), capture_output=True, text=True, timeout=120)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("-> build 92006", out.stdout)  # one above App Store Connect's 92005
        self.assertIn("1.1.0 is WAITING_FOR_REVIEW", out.stdout)
        self.assertIn("-authenticationKeyID <key-id> -authenticationKeyIssuerID <issuer-id>", out.stdout)
        for text in (out.stdout + out.stderr, self.log.read_text()):
            self.assertNotIn(self.secret_line, text)
            self.assertNotIn("BEGIN PRIVATE KEY", text)
        self.assertNotIn("TESTKEY123", out.stdout)
        self.assertNotIn("00000000-1111", out.stdout)
        self.assertIn("env TESTKEY123|%s|1" % self.key, self.log.read_text())
        self.assertFalse((self.cfg / "state.json").exists())
        self.assertFalse((self.tmp / "work").exists())

    def ship_zayd(self, *extra):
        self.write_config(self.config_text.replace("OWN_", "ZAYD_"))
        return subprocess.run([str(TOOL / "ship.sh"), "ship", "--dry-run", "--profile", "zayd", *extra, "origin/main"],
                              env=dict(os.environ, **self.env), capture_output=True, text=True, timeout=120)

    def test_zayd_identifier_changes_wait_for_yes(self):
        out = self.ship_zayd()
        self.assertEqual(out.returncode, 1)
        self.assertRegex(out.stdout, r"MISS\s+id local.test.app.widgets\s+not registered")
        self.assertRegex(out.stdout, r"OK\s+id local.test.app.share\s+APP_GROUPS")
        self.assertIn("on Zayd's team", out.stderr)
        self.assertNotIn("xcodebuild", out.stdout)
        out = self.ship_zayd("--yes")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("-> build 92006", out.stdout)

    def test_bootstrap_on_zayds_team_changes_nothing_without_yes(self):
        self.write_config(self.config_text.replace("OWN_", "ZAYD_") + "ZAYD_GROUP=Core\n")
        out = subprocess.run([str(TOOL / "ship.sh"), "bootstrap", "--profile", "zayd"], env=dict(os.environ, **self.env),
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("$ asc bundle-ids create --identifier local.test.app.widgets --name Prometheus\\ Widgets", out.stdout)
        self.assertIn("--bundle <new id of local.test.app.widgets> --capability APP_GROUPS", out.stdout)
        self.assertIn("local.test.app: APP_GROUPS already on", out.stdout)
        self.assertIn("Nothing changed (no --yes).", out.stdout)
        calls = [c for c in self.log.read_text().splitlines() if not c.startswith("env ")]
        self.assertFalse([c for c in calls if re.search(r"\b(create|add|add-testers|update|upload|delete)\b", c)], calls)

    def test_check_runs_the_remote_checks_read_only(self):
        self.write_config(self.config_text.replace("OWN_", "ZAYD_") + "ZAYD_GROUP=Core\n")
        out = subprocess.run([str(TOOL / "ship.sh"), "check", "--profile", "zayd"], env=dict(os.environ, **self.env),
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(out.returncode, 1)
        for pattern in (r"OK\s+app record\s+local.test.app is app 6700000001", r"OK\s+key team\s+TEAM987654",
                        r"MISS\s+tester group\s+no internal group 'Core'", r"OK\s+version train\s+1.1.0 is WAITING",
                        r"INFO\s+App Store Connect\s+highest build: 92005"):
            self.assertRegex(out.stdout, pattern)
        self.assertNotIn("BLOCK", out.stdout)
        calls = [c for c in self.log.read_text().splitlines() if not c.startswith("env ")]
        self.assertFalse([c for c in calls if re.search(r"\b(create|add|update|upload|delete)\b", c)], calls)

    def test_key_add_moves_the_download_and_records_it(self):
        home, downloads = self.tmp / "home", self.tmp / "home" / "Downloads"
        downloads.mkdir(parents=True)
        src = downloads / "AuthKey_NEWKEY4567.p8"
        shutil.copy(self.key, src)
        out = subprocess.run([str(TOOL / "ship.sh"), "key-add", str(src), "--issuer", "11111111-2222-3333-4444-555555555555",
                              "--profile", "own"], env=dict(os.environ, **self.env, HOME=str(home)),
                             capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stderr)
        dest = home / ".appstoreconnect" / "private_keys" / "AuthKey_NEWKEY4567.p8"
        self.assertFalse(src.exists())
        self.assertEqual(dest.stat().st_mode & 0o777, 0o600)
        self.assertEqual(dest.read_text(), self.key.read_text())
        config = (self.cfg / "config.env").read_text()
        self.assertIn("OWN_KEY_ID=NEWKEY4567\n", config)
        self.assertIn("OWN_ISSUER_ID=11111111-2222-3333-4444-555555555555\n", config)
        self.assertEqual(config.count("OWN_KEY_ID="), 1)
        self.assertEqual((self.cfg / "config.env").stat().st_mode & 0o777, 0o600)
        self.assertNotIn(self.secret_line, out.stdout + out.stderr)

    def test_wait_retries_while_a_fresh_upload_is_not_visible(self):
        script = LIBS + "; cfg_load; profile_load own; wait_processed --app 1 --build-number 92001 --platform IOS"
        out = bash(script, dict(self.env, FAKE_WAIT_FAILS="2", HMTF_RETRY_SLEEP="0"))
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertEqual(out.stdout.count("not visible yet"), 2)
        out = bash(script, dict(self.env, FAKE_WAIT_FAILS="9", HMTF_RETRY_SLEEP="0"))
        self.assertNotEqual(out.returncode, 0)  # gives up after six tries

    def test_check_flags_a_readable_key(self):
        self.key.chmod(0o644)
        out = bash(LIBS + "; cfg_load; profile_load own; key_file_check", self.env)
        self.assertRegex(out.stdout, r"MISS\s+API key file\s+mode 644: chmod 600")
        self.key.chmod(0o600)
        out = bash(LIBS + "; cfg_load; profile_load own; key_file_check; have_key && echo usable", self.env)
        self.assertRegex(out.stdout, r"OK\s+API key file")
        self.assertIn("usable", out.stdout)


class SigningCheckTests(Scratch):
    """verify_bundles in IPA mode on real code signatures: ad-hoc signed copies of /usr/bin/true with crafted
    entitlements, and a fake App Store profile wrapped in CMS by a throwaway certificate."""
    TEAM, ID = "TEAM987654", "local.test.app"
    PARTS = (("Hermes.app/PlugIns/PrometheusShare.appex", ".share"), ("Hermes.app/PlugIns/PrometheusNotification.appex",
             ".notification"), ("Hermes.app/PlugIns/PrometheusWidgets.appex", ".widgets"), ("Hermes.app", ""))

    def sign(self, rel, suffix, aps="production", devices=False):
        import datetime, plistlib
        bundle, t, b = self.tmp / "Payload" / rel, self.TEAM, self.ID
        bundle.mkdir(parents=True, exist_ok=True)
        plistlib.dump({"CFBundleIdentifier": b + suffix, "CFBundleVersion": "92001", "CFBundleShortVersionString": "1.1.0",
                       "CFBundleExecutable": "bin"}, (bundle / "Info.plist").open("wb"))
        shutil.copy("/usr/bin/true", bundle / "bin")
        ents = {"com.apple.developer.team-identifier": t}
        if suffix in ("", ".share", ".widgets"):
            ents["com.apple.security.application-groups"] = ["group." + b]
        if suffix in ("", ".notification"):
            ents["keychain-access-groups"] = ["%s.%s.push" % (t, b)]
        if suffix == "":
            ents.update({"aps-environment": aps, "com.apple.developer.usernotifications.time-sensitive": True})
        prof = {"TeamIdentifier": [t], "ExpirationDate": datetime.datetime(2099, 1, 1), "Entitlements": {"get-task-allow": devices}}
        if devices:
            prof["ProvisionedDevices"] = ["00008110-000000000000001E"]
        plistlib.dump(ents, (self.tmp / "e.plist").open("wb"))
        plistlib.dump(prof, (self.tmp / "p.plist").open("wb"))
        run = lambda cmd: subprocess.run(cmd, shell=True, check=True, capture_output=True, cwd=self.tmp)
        run("openssl cms -sign -binary -nodetach -outform DER -in p.plist -signer s.pem -inkey s.key -out '%s'"
            % (bundle / "embedded.mobileprovision"))
        run("codesign --force -s - --entitlements e.plist '%s'" % bundle)

    def verify(self):
        script = LIBS + ("; cfg_load /dev/null; profile_load own; P_TEAM_ID=%s; P_BUNDLE_ID=%s; BUILD=92001; VERSION=1.1.0;"
                         " WORK_DIR=%s; verify_bundles %s ipa") % (self.TEAM, self.ID, self.tmp / "w", self.tmp / "Payload")
        return bash(script, self.env)

    def test_ipa_check_passes_app_store_signing_and_names_each_fault(self):
        # RSA: macOS `security cms` rejects LibreSSL's explicit-parameter EC certificates ("invalid key").
        subprocess.run("openssl req -x509 -newkey rsa:2048 -nodes -keyout s.key -out s.pem -days 1 -subj /CN=throwaway",
                       shell=True, check=True, capture_output=True, cwd=self.tmp)
        for rel, suffix in self.PARTS:
            self.sign(rel, suffix)
        out = self.verify()
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertEqual(out.stdout.count("OK  "), 4)
        self.sign("Hermes.app", "", aps="development", devices=True)
        out = self.verify()
        self.assertNotEqual(out.returncode, 0)
        self.assertRegex(out.stdout, r"MISS\s+Hermes.app\s+wrong: aps-environment profile-has-devices profile-get-task-allow")


if __name__ == "__main__":
    unittest.main()
