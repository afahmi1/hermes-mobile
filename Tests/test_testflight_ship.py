"""Tools/testflight/ship.sh: config parsing, build numbers, the version train and the API-key path.

Offline: a fake `asc` on PATH answers with canned JSON, and the only key is a throwaway EC key made here.
Run: python3 -m unittest Tests.test_testflight_ship (or discover with -p 'test_*.py').
"""
import datetime
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import time
import unittest
import uuid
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


# The four targets' .entitlements as App/ has them. Fixed here so the tests do not follow the real repo.
ENTITLEMENTS = {
    "App/Resources/HermesMobile.entitlements": {
        "keychain-access-groups": ["$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)", "$(AppIdentifierPrefix)$(HERMES_BUNDLE_ID).push"],
        "aps-environment": "$(APS_ENVIRONMENT)", "com.apple.developer.usernotifications.time-sensitive": True,
        "com.apple.security.application-groups": ["group.$(HERMES_BUNDLE_ID)"]},
    "App/ShareExtension/ShareExtension.entitlements": {"com.apple.security.application-groups": ["group.$(HERMES_BUNDLE_ID)"]},
    "App/NotificationService/NotificationService.entitlements": {"keychain-access-groups": ["$(AppIdentifierPrefix)$(HERMES_BUNDLE_ID).push"]},
    "App/Widgets/Widgets.entitlements": {"com.apple.security.application-groups": ["group.$(HERMES_BUNDLE_ID)"]},
}


def make_repo(root, version="1.1.0", build=92, entitlements=None, origin=False):
    """A small git repo shaped like this one (Base.xcconfig, the four .entitlements files) with origin/main on it.
    origin=True gives it a real bare origin to fetch from and push tags to."""
    repo = root / "repo"
    git = lambda *a: subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True, text=True).stdout
    (repo / "App" / "Config").mkdir(parents=True)
    (repo / "App" / "Config" / "Base.xcconfig").write_text(
        "MARKETING_VERSION = %s\nCURRENT_PROJECT_VERSION = %d\nHERMES_BUNDLE_ID = com.example.hermesmobile\n" % (version, build))
    for rel, ents in (entitlements or ENTITLEMENTS).items():
        (repo / rel).parent.mkdir(parents=True, exist_ok=True)
        with (repo / rel).open("wb") as f:
            plistlib.dump(ents, f)
    git("init", "-q", "-b", "main")
    git("config", "user.email", "t@example.com"); git("config", "user.name", "t")
    git("add", "-A"); git("commit", "-qm", "Add the app")
    if origin:
        bare = root / "origin.git"
        subprocess.run(["git", "init", "-q", "--bare", str(bare)], check=True)
        git("remote", "add", "origin", str(bare)); git("push", "-q", "origin", "main"); git("fetch", "-q", "origin")
    else:
        git("update-ref", "refs/remotes/origin/main", "HEAD")
    return repo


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
        # origin/main at 1.1.0 (92), as the canned App Store Connect answers assume; not the real repo's main.
        repo = make_repo(self.tmp)
        self.env.update(HM_TESTFLIGHT_REPO=str(repo), REPO=str(repo))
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


MLIBS = LIBS + "; . lib/key.sh; . lib/manual.sh; . lib/upload.sh; . lib/kit.sh"

# Fakes for manual signing. None of them touches the real keychain, Xcode account or network.
FAKE_SECURITY = r"""#!/bin/bash
# Lists identities from a file and decodes profiles with openssl, so no keychain is involved (the real
# `security cms -D` needs a default keychain, and HOME is a temp folder). Anything else is refused.
printf '%s\n' "$*" >> "$FAKE_LOG.security"
case "$1" in
  find-identity) cat "$FAKE_IDENTITIES" ;;
  cms) while [ $# -gt 0 ]; do if [ "$1" = -i ]; then in=$2; fi; shift; done
    exec openssl cms -verify -noverify -inform DER -in "$in" 2>/dev/null ;;
  *) echo "fake security: refused $1" >&2; exit 1 ;;
esac
"""
FAKE_CODESIGN = r"""#!/bin/bash
# Checks go to the real codesign. Signing (the key probe) answers as FAKE_CODESIGN says.
case " $* " in *" --verify "*|*" -d "*) exec /usr/bin/codesign "$@" ;; esac
printf '%s\n' "$*" >> "$FAKE_LOG.codesign"
case "${FAKE_CODESIGN:-ok}" in
  ok) exit 0 ;;
  hang) exec sleep 30 ;; # what codesign does while a keychain prompt waits at the Mac
  *) echo "$FAKE_CODESIGN" >&2; exit 1 ;;
esac
"""
FAKE_CURL = r"""#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_LOG.curl"
[ -n "${FAKE_STORE_VERSION:-}" ] || { echo "curl: (6) Could not resolve host: itunes.apple.com" >&2; exit 6; }
printf '{"resultCount":1,"results":[{"bundleId":"local.test.app","version":"%s"}]}\n' "$FAKE_STORE_VERSION"
"""
FAKE_DEFAULTS = r"""#!/bin/bash
if [ "$1 $2" = "export com.apple.dt.Xcode" ] && [ -f "$FAKE_XCODE_PREFS" ]; then exec cat "$FAKE_XCODE_PREFS"; fi
exit 1
"""
FAKE_XCODEBUILD = r'''#!/usr/bin/env python3
"""Fake xcodebuild: -version; archive makes four ad-hoc signed bundles shaped like the app; -exportArchive makes
an IPA (destination export) or pretends to upload (destination upload). Every call is logged."""
import datetime, os, plistlib, shutil, subprocess, sys, tempfile
args = sys.argv[1:]
with open(os.environ["FAKE_LOG"] + ".xcodebuild", "a") as log:
    log.write(" ".join(args) + "\n")
opt = lambda name: args[args.index(name) + 1]
keys = os.environ["FAKE_SIGNER_DIR"]
PARTS = (("Hermes.app/PlugIns/PrometheusShare.appex", ".share"), ("Hermes.app/PlugIns/PrometheusNotification.appex",
         ".notification"), ("Hermes.app/PlugIns/PrometheusWidgets.appex", ".widgets"), ("Hermes.app", ""))


def sign(bundle, team, bid, suffix, aps="production"):
    ents = {"com.apple.developer.team-identifier": team}
    if suffix in ("", ".share", ".widgets"):
        ents["com.apple.security.application-groups"] = ["group." + bid]
    if suffix in ("", ".notification"):
        ents["keychain-access-groups"] = ["%s.%s.push" % (team, bid)]
    if suffix == "":
        ents.update({"aps-environment": aps, "com.apple.developer.usernotifications.time-sensitive": True})
    prof = {"TeamIdentifier": [team], "ExpirationDate": datetime.datetime(2099, 1, 1), "Entitlements": {"get-task-allow": False}}
    with tempfile.TemporaryDirectory() as tmp:
        e, p = os.path.join(tmp, "e.plist"), os.path.join(tmp, "p.plist")
        with open(e, "wb") as f:
            plistlib.dump(ents, f)
        with open(p, "wb") as f:
            plistlib.dump(prof, f)
        subprocess.run(["openssl", "cms", "-sign", "-binary", "-nodetach", "-outform", "DER", "-in", p, "-signer", keys + "/s.pem",
                        "-inkey", keys + "/s.key", "-out", bundle + "/embedded.mobileprovision"], check=True, capture_output=True)
        subprocess.run(["/usr/bin/codesign", "--force", "-s", "-", "--entitlements", e, bundle], check=True, capture_output=True)


if args == ["-version"]:
    print("Xcode 27.0\nBuild version 27A1")
elif "-exportArchive" in args:
    with open(opt("-exportOptionsPlist"), "rb") as f:
        options = plistlib.load(f)
    os.makedirs(opt("-exportPath"), exist_ok=True)
    if options["destination"] == "upload":
        if os.environ.get("FAKE_UPLOAD_FAIL"):
            print("error: ITMS-90189: Redundant Binary Upload")
            sys.exit(70)
        print("Progress 100%: Upload succeeded.\n** EXPORT SUCCEEDED **")
        sys.exit(0)
    with tempfile.TemporaryDirectory() as tmp:
        app = os.path.join(tmp, "Payload", "Hermes.app")
        shutil.copytree(os.path.join(opt("-archivePath"), "Products", "Applications", "Hermes.app"), app, symlinks=True)
        if os.environ.get("FAKE_BAD_EXPORT"):  # signed for development push: the IPA check must stop it
            with open(app + "/Info.plist", "rb") as f:
                bid = plistlib.load(f)["CFBundleIdentifier"]
            sign(app, options["teamID"], bid, "", aps="development")
        subprocess.run(["zip", "-qry", os.path.join(opt("-exportPath"), "Hermes.ipa"), "Payload"], cwd=tmp, check=True)
    print("** EXPORT SUCCEEDED **")
elif args[-1:] == ["archive"]:
    conf = {}
    for name in ("Base.xcconfig", "Signing.xcconfig"):
        with open(os.path.join(os.path.dirname(opt("-project")), "Config", name)) as f:
            for line in f:
                if "=" in line and not line.lstrip().startswith("//"):
                    key, value = line.split("=", 1)
                    conf[key.strip()] = value.strip()
    for rel, suffix in PARTS:
        bundle = os.path.join(opt("-archivePath"), "Products", "Applications", rel)
        os.makedirs(bundle, exist_ok=True)
        with open(bundle + "/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleIdentifier": conf["HERMES_BUNDLE_ID"] + suffix, "CFBundleExecutable": "bin",
                           "CFBundleVersion": conf["CURRENT_PROJECT_VERSION"], "CFBundleShortVersionString": conf["MARKETING_VERSION"]}, f)
        shutil.copy("/usr/bin/true", bundle + "/bin")
        sign(bundle, conf["DEVELOPMENT_TEAM"], conf["HERMES_BUNDLE_ID"], suffix)
    print("** ARCHIVE SUCCEEDED **")
else:
    sys.exit(64)
'''
NAMES = {"": "Test App Profile", ".share": "Test Share Profile", ".notification": "Test Notification Profile",
         ".widgets": "Test Widgets Profile"}


class ManualFixture(Scratch):
    """Manual signing against fakes: real CMS-wrapped App Store profiles made here for a throwaway distribution
    certificate, and fake security, codesign, xcodebuild, curl and defaults on PATH. HOME is a temp folder."""
    TEAM, ID = "TEAM987654", "local.test.app"

    @classmethod
    def setUpClass(cls):
        cls.keys = Path(tempfile.mkdtemp(prefix="hmtf-keys-"))
        # Fixed command strings, no outside input: shell=True only spares quoting here.
        run = lambda cmd: subprocess.run(cmd, shell=True, check=True, capture_output=True, cwd=cls.keys)
        # RSA: macOS `security cms` rejects LibreSSL's explicit-parameter EC certificates ("invalid key").
        run("openssl req -x509 -newkey rsa:2048 -nodes -keyout s.key -out s.pem -days 1 -subj /CN=throwaway")
        for name in ("dist", "other"):
            run("openssl req -x509 -newkey rsa:2048 -nodes -keyout %s.key -out %s.pem -days 400 -subj /CN=Distribution" % (name, name))
            run("openssl x509 -in %s.pem -outform der -out %s.der" % (name, name))
        cls.der = {n: (cls.keys / (n + ".der")).read_bytes() for n in ("dist", "other")}
        cls.sha = {n: hashlib.sha1(d).hexdigest().upper() for n, d in cls.der.items()}

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.keys, ignore_errors=True)

    def setUp(self):
        super().setUp()
        self.home, self.pp, self.bin = self.tmp / "home", self.tmp / "profiles", self.tmp / "bin"
        for folder in (self.home, self.pp, self.bin):
            folder.mkdir()
        for name, text in (("security", FAKE_SECURITY), ("codesign", FAKE_CODESIGN), ("curl", FAKE_CURL), ("defaults", FAKE_DEFAULTS),
                           ("xcodebuild", FAKE_XCODEBUILD), ("ioreg", "#!/bin/bash\nexit 0\n"), ("caffeinate", "#!/bin/bash\nexit 0\n")):
            (self.bin / name).write_text(text)
            (self.bin / name).chmod(0o755)
        self.ids = self.tmp / "identities.txt"
        self.good_ids = '  1) %s "Apple Distribution: TEST (TEAM987654)"\n     1 valid identities found\n' % self.sha["dist"]
        self.ids.write_text(self.good_ids)
        prefs = self.tmp / "xcode.plist"
        with prefs.open("wb") as f:
            plistlib.dump({"DVTDeveloperAccountManagerAppleIDLists": {"IDE.Identifiers.Prod": [{"identifier": "0F0F0F0F-1111"}]}}, f)
        self.repo = make_repo(self.tmp, version="1.1.1", build=93, origin=True)
        self.env.update(PATH="%s:%s" % (self.bin, os.environ["PATH"]), HOME=str(self.home), FAKE_LOG=str(self.tmp / "fake"),
                        FAKE_IDENTITIES=str(self.ids), FAKE_XCODE_PREFS=str(prefs), FAKE_SIGNER_DIR=str(self.keys),
                        FAKE_STORE_VERSION="1.1.0", HM_TESTFLIGHT_PROFILES_DIR=str(self.pp), HM_TESTFLIGHT_PROBE_SECS="3",
                        HM_TESTFLIGHT_ARCHIVES_DIR=str(self.tmp / "archives"), HM_TESTFLIGHT_REPO=str(self.repo), REPO=str(self.repo))
        self.write_config("ZAYD_TEAM_ID=%s\nZAYD_BUNDLE_ID=%s\nZAYD_SIGNING=manual\nZAYD_CERT_SHA1=%s\n" % (self.TEAM, self.ID, self.sha["dist"])
                          + "".join("ZAYD_PROFILE_%s=%s\n" % ((s[1:] or "app").upper(), n) for s, n in NAMES.items()))
        self.files = {}
        for suffix in NAMES:
            self.profile(suffix)

    def profile(self, suffix, cert="dist", expires=None, devices=False, drop=(), folder=None, name=None):
        """An App Store profile for one bundle, CMS-wrapped like Apple's and filed by UUID. In the installed folder
        it replaces the bundle's earlier one."""
        t, b = self.TEAM, self.ID
        ents = {"application-identifier": "%s.%s%s" % (t, b, suffix), "get-task-allow": devices,
                "com.apple.developer.team-identifier": t, "keychain-access-groups": ["%s.*" % t, "com.apple.token"]}
        if suffix in ("", ".share", ".widgets"):
            ents["com.apple.security.application-groups"] = ["group." + b]
        if suffix == "":
            ents.update({"aps-environment": "production", "com.apple.developer.usernotifications.time-sensitive": True})
        for key in drop:
            ents.pop(key)
        prof = {"Name": name or NAMES[suffix], "UUID": str(uuid.uuid4()).upper(), "TeamIdentifier": [t], "Entitlements": ents,
                "ExpirationDate": expires or datetime.datetime(2099, 1, 1), "DeveloperCertificates": [self.der[cert]]}
        if devices:
            prof["ProvisionedDevices"] = ["00008110-000000000000001E"]
        plain, path = self.tmp / "p.plist", (folder or self.pp) / ("%s.mobileprovision" % prof["UUID"])
        with plain.open("wb") as f:
            plistlib.dump(prof, f)
        subprocess.run(["openssl", "cms", "-sign", "-binary", "-nodetach", "-outform", "DER", "-in", str(plain), "-signer",
                        str(self.keys / "s.pem"), "-inkey", str(self.keys / "s.key"), "-out", str(path)], check=True, capture_output=True)
        if folder is None:
            if suffix in self.files:
                self.files[suffix].unlink()
            self.files[suffix] = path
        return path

    def ship(self, *args, **env):
        return subprocess.run([str(TOOL / "ship.sh"), *args], env={**os.environ, **self.env, **env},
                              capture_output=True, text=True, timeout=180)

    def fake_log(self, tool):
        path = Path("%s.%s" % (self.tmp / "fake", tool))
        return path.read_text() if path.exists() else ""

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.repo), *args], check=True, capture_output=True, text=True).stdout


class ManualCheckTests(ManualFixture):
    """`check` with SIGNING=manual: one line per item, exit 1 on any MISS, the keychain only read."""

    def test_check_passes_on_a_good_kit_and_only_reads_the_keychain(self):
        out = self.ship("check")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        for pattern in (r"OK\s+signing\s+manual", r"OK\s+certificate\s+Apple Distribution: TEST \(TEAM987654\), %s" % self.sha["dist"][:10],
                        r"OK\s+targets\s+app, share, notification, widgets", r"OK\s+profile app\s+'Test App Profile' \(\w{8}\), App Store",
                        r"OK\s+entitlements app\s+grants every entitlement the target asks for \(4\)", r"OK\s+profile widgets",
                        r"OK\s+entitlements notification", r"OK\s+private key\s+signs without a prompt",
                        r"OK\s+Xcode account\s+1 Apple ID signed in \(not shown\)", r"OK\s+store version\s+1.1.0 is live; 1.1.1 is higher",
                        r"INFO\s+next build\s+94 or higher"):
            self.assertRegex(out.stdout, pattern)
        for line in ("API key ID", "issuer ID", "API key file", "tester group", "BLOCK"):
            self.assertNotIn(line, out.stdout)
        self.assertNotIn("0F0F0F0F", out.stdout + out.stderr)  # the Xcode account is never printed
        calls = self.fake_log("security").splitlines()
        self.assertTrue(calls and all(c.startswith(("find-identity", "cms -D")) for c in calls), calls)
        self.assertEqual(len(self.fake_log("codesign").splitlines()), 1)  # one throwaway probe

    def test_check_fails_on_an_expired_profile_and_warns_before_expiry(self):
        soon = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None) + datetime.timedelta(days=10)
        self.profile(".widgets", expires=soon)
        out = self.ship("check")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertRegex(out.stdout, r"WARN\s+profile widgets\s+'Test Widgets Profile' expires %s \(in (9|10) days\): "
                                     r"Zayd must issue new profiles" % soon.strftime("%Y-%m-%d"))
        self.profile(".share", expires=datetime.datetime(2020, 1, 1))
        out = self.ship("check")
        self.assertEqual(out.returncode, 1)
        self.assertRegex(out.stdout, r"MISS\s+profile share\s+'Test Share Profile': expired 2020-01-01. Ask Zayd for new profiles")

    def test_check_fails_when_a_profile_lacks_an_entitlement(self):
        widgets = self.repo / "App" / "Widgets" / "Widgets.entitlements"
        with widgets.open("wb") as f:  # a new capability lands in the repo
            plistlib.dump(dict(ENTITLEMENTS["App/Widgets/Widgets.entitlements"], **{"com.apple.developer.icloud-services": ["CloudKit"]}), f)
        self.git("commit", "-qam", "Sync widgets through iCloud")
        self.profile("", drop=("aps-environment",))
        out = self.ship("check", "--ref", "main")
        self.assertEqual(out.returncode, 1)
        self.assertRegex(out.stdout, r"MISS\s+entitlements widgets\s+the profile does not grant com.apple.developer.icloud-services: "
                                     r"ask Zayd for new profiles")
        self.assertRegex(out.stdout, r"MISS\s+entitlements app\s+the profile does not grant aps-environment")
        self.assertRegex(out.stdout, r"OK\s+entitlements share")

    def test_check_fails_on_a_profile_for_another_certificate(self):
        self.profile(".notification", cert="other")
        out = self.ship("check")
        self.assertEqual(out.returncode, 1)
        self.assertRegex(out.stdout, r"MISS\s+profile notification\s+'Test Notification Profile': made for another certificate, "
                                     r"not %s" % self.sha["dist"][:10])

    def test_check_fails_when_the_key_waits_on_a_prompt(self):
        started = time.monotonic()
        out = self.ship("check", FAKE_CODESIGN="hang")
        self.assertLess(time.monotonic() - started, 25)
        self.assertEqual(out.returncode, 1)
        self.assertRegex(out.stdout, r"MISS\s+private key\s+codesign waited 3s: macOS is asking at the Mac to use the key. "
                                     r"At the Mac, type the login password .*click Always Allow")

    def test_check_names_what_is_not_installed(self):
        self.files[""].unlink()
        self.ids.write_text("     0 valid identities found\n")
        out = self.ship("check")
        self.assertEqual(out.returncode, 1)
        self.assertRegex(out.stdout, r"MISS\s+profile app\s+'Test App Profile' is not installed: hm-testflight kit-add")
        self.assertRegex(out.stdout, r"MISS\s+certificate\s+%s is not in the login keychain" % self.sha["dist"][:10])
        self.assertRegex(out.stdout, r"OK\s+profile share")


class VersionGuardTests(ManualFixture):
    def guard(self, live, version, mode="ship"):
        return bash(MLIBS + "; cfg_load; profile_load zayd; store_guard %s %s" % (version, mode), dict(self.env, FAKE_STORE_VERSION=live))

    def test_guard_stops_at_an_equal_or_lower_live_version(self):
        out = self.guard("1.1.1", "1.1.1")
        self.assertEqual(out.returncode, 1)
        self.assertRegex(out.stdout, r"MISS\s+store version\s+1.1.1 is live and Apple refuses 1.1.1: pass --marketing-version 1.1.2")
        out = self.guard("1.2.0", "1.1.1")
        self.assertEqual(out.returncode, 1)
        self.assertIn("--marketing-version 1.2.1", out.stdout)
        out = self.guard("1.1.0", "1.1.1")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertRegex(out.stdout, r"OK\s+store version\s+1.1.0 is live; 1.1.1 is higher")
        out = self.guard("", "1.1.1")  # the lookup fails: warn and go on
        self.assertEqual(out.returncode, 0)
        self.assertRegex(out.stdout, r"WARN\s+store version\s+App Store lookup failed; going on")
        out = self.guard("1.1.1", "1.1.1", "check")
        self.assertEqual(out.returncode, 0)
        self.assertRegex(out.stdout, r"WARN\s+store version\s+1.1.1 is live; ship stops on 1.1.1")
        self.assertIn("itunes.apple.com/lookup?bundleId=local.test.app", self.fake_log("curl"))

    def test_ship_stops_before_the_archive_while_the_version_is_live(self):
        out = self.ship("ship", "--dry-run", FAKE_STORE_VERSION="1.1.1")
        self.assertEqual(out.returncode, 1)
        self.assertIn("-> build 94", out.stdout)
        self.assertRegex(out.stdout, r"MISS\s+store version\s+1.1.1 is live")
        self.assertNotIn("5. Archive", out.stdout)
        self.assertIn("stopped before the archive", out.stderr)
        out = self.ship("ship", "--dry-run", "--marketing-version", "1.1.2", FAKE_STORE_VERSION="1.1.1")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("MARKETING_VERSION = 1.1.2", out.stdout)


class ManualShipTests(ManualFixture):
    def test_dry_run_prints_manual_signing_two_exports_and_no_key_flags(self):
        out = self.ship("ship", "--dry-run")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("-> build 94", out.stdout)
        archive = [l for l in out.stdout.splitlines() if "xcodebuild -project" in l]
        self.assertEqual(len(archive), 1, out.stdout)
        for setting in ("CODE_SIGN_STYLE=Manual", "CODE_SIGN_IDENTITY=Apple\\ Distribution", "DEVELOPMENT_TEAM=TEAM987654",
                        "PROFILE_local_test_app=Test\\ App\\ Profile", "PROFILE_local_test_app_widgets=Test\\ Widgets\\ Profile",
                        "PROVISIONING_PROFILE_SPECIFIER=\\$\\(PROFILE_\\$\\(PRODUCT_BUNDLE_IDENTIFIER:c99extidentifier\\)\\)"):
            self.assertIn(setting, archive[0])
        self.assertEqual(out.stdout.count("xcodebuild -exportArchive"), 2)
        self.assertIn("ExportOptions-export.plist: app-store-connect, destination export, manual signing", out.stdout)
        self.assertIn("ExportOptions-upload.plist: the same, destination upload", out.stdout)
        self.assertIn("push --quiet origin refs/tags/build-94", out.stdout)
        for flag in ("-allowProvisioningUpdates", "-authenticationKey", "$ asc "):
            self.assertNotIn(flag, out.stdout)
        self.assertEqual(self.fake_log("xcodebuild"), "")
        self.assertEqual(self.fake_log("codesign"), "")  # the key probe signs nothing in a dry run
        self.assertRegex(out.stdout, r"INFO\s+private key\s+not tried in a dry run")
        self.assertFalse((self.cfg / "state.json").exists())
        self.assertFalse((self.tmp / "work").exists())
        self.assertEqual(self.git("tag", "-l"), "")

    def test_failed_ipa_check_uploads_nothing(self):
        out = self.ship("ship", FAKE_BAD_EXPORT="1")
        self.assertEqual(out.returncode, 1, out.stdout + out.stderr)
        self.assertIn("IPA check failed; nothing was uploaded", out.stderr)
        self.assertRegex(out.stdout, r"MISS\s+Hermes.app\s+wrong: aps-environment")
        calls = self.fake_log("xcodebuild")
        self.assertIn("ExportOptions-export.plist", calls)
        self.assertNotIn("ExportOptions-upload.plist", calls)
        self.assertFalse((self.cfg / "state.json").exists())
        self.assertEqual(self.git("ls-remote", "--tags", "origin"), "")

    def test_no_upload_stops_after_the_signed_ipa_check(self):
        out = self.ship("ship", "--no-upload")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("Stopped after the IPA check (--no-upload). Nothing was uploaded.", out.stdout)
        self.assertEqual(len(re.findall(r"OK\s+PrometheusWidgets.appex\s+local.test.app.widgets 1.1.1 \(94\)", out.stdout)), 2)
        self.assertEqual(len(self.fake_log("xcodebuild").splitlines()), 2)  # archive and export only
        self.assertEqual(len(list((self.tmp / "work").rglob("Hermes.ipa"))), 1)
        self.assertFalse((self.cfg / "state.json").exists())

    def test_upload_records_the_ship_tags_it_and_keeps_the_archive(self):
        out = self.ship("ship")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        calls = self.fake_log("xcodebuild").splitlines()
        self.assertEqual(len(calls), 3, calls)  # archive, export, upload
        self.assertIn("CODE_SIGN_STYLE=Manual", calls[0])
        self.assertIn("ExportOptions-export.plist", calls[1])
        self.assertIn("ExportOptions-upload.plist", calls[2])
        self.assertFalse([c for c in calls if "-authenticationKey" in c or "-allowProvisioningUpdates" in c])
        with next((self.tmp / "work").rglob("ExportOptions-upload.plist")).open("rb") as f:
            options = plistlib.load(f)
        self.assertEqual((options["destination"], options["signingStyle"], options["signingCertificate"]), ("upload", "manual", self.sha["dist"]))
        self.assertEqual(options["provisioningProfiles"], {self.ID + s: n for s, n in NAMES.items()})
        state = json.loads((self.cfg / "state.json").read_text())
        self.assertEqual((state["zayd"]["build"], state["zayd"]["version"]), (94, "1.1.1"))
        self.assertIn("refs/tags/build-94", self.git("ls-remote", "--tags", "origin"))
        self.assertEqual(self.git("cat-file", "-t", "build-94").strip(), "tag")  # annotated
        kept = list((self.tmp / "archives").glob("*/zayd-94-*.xcarchive"))
        self.assertEqual([k.parent.name for k in kept], [datetime.date.today().isoformat()])
        self.assertFalse(list((self.tmp / "work").rglob("*.xcarchive")))
        self.assertIn("Not done: without an API key this cannot watch processing, add the build to a tester group", out.stdout)
        self.assertIn("App Store Connect > Apps > Prometheus > TestFlight", out.stdout)

    def test_an_existing_tag_is_left_alone(self):
        self.git("tag", "-a", "build-77", "-m", "earlier", "HEAD")
        out = bash(MLIBS + "; cfg_load; profile_load zayd; BUILD=77; VERSION=1.1.1; SHA=$(git -C \"$REPO\" rev-parse HEAD); tag_build",
                   self.env)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("tag build-77 exists already", out.stdout)
        self.assertEqual(self.git("ls-remote", "--tags", "origin"), "")


class KitAddTests(ManualFixture):
    def test_kit_add_installs_profiles_records_them_and_prints_the_import(self):
        kit = self.tmp / "kit"
        kit.mkdir()
        for path in self.files.values():
            path.unlink()
        for suffix in NAMES:
            self.profile(suffix, folder=kit)
        self.profile(".share", folder=kit, devices=True, name="Dev Share")  # a development profile: skipped
        (kit / "Kit.p12").write_bytes(os.urandom(64))  # stands in for the .p12, which kit-add never opens
        self.write_config("ZAYD_TEAM_ID=%s\nZAYD_BUNDLE_ID=%s\n" % (self.TEAM, self.ID))
        self.ids.write_text("     0 valid identities found\n")
        out = self.ship("kit-add", str(kit))
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertEqual(len(list(self.pp.glob("*.mobileprovision"))), 4)
        self.assertRegex(out.stdout, r"skipped \S+: lists devices")
        config = (self.cfg / "config.env").read_text()
        for line in ["ZAYD_SIGNING=manual", "ZAYD_CERT_SHA1=" + self.sha["dist"]] + [
                "ZAYD_PROFILE_%s=%s" % ((s[1:] or "app").upper(), n) for s, n in NAMES.items()]:
            self.assertIn(line + "\n", config)
        self.assertEqual((self.cfg / "config.env").stat().st_mode & 0o777, 0o600)
        self.assertIn("security import '%s' -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign" % (kit / "Kit.p12"), out.stdout)
        self.assertNotIn(" -P ", out.stdout)
        self.assertFalse([c for c in self.fake_log("security").splitlines() if not c.startswith(("find-identity", "cms -D"))])
        self.assertEqual(list(self.tmp.rglob("*.p12")), [kit / "Kit.p12"])
        self.ids.write_text(self.good_ids)  # after the owner imports it
        out = self.ship("check")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)


if __name__ == "__main__":
    unittest.main()
