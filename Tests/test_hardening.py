"""Regressions for faults that lost chats, stopped the bridge at startup or dropped a connection."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import io
import json
import sqlite3
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_receipts
import bridge_turns
import hermes_mobile_bridge as bridge


def gateway(rows, pins_outside=True):
    """Mirror the gateway listing: a LIMIT/OFFSET window over every row, then pins the window missed."""
    def gw(method, pid, path, body=None, timeout=20):
        query = dict(part.split("=") for part in path.split("?")[1].split("&"))
        limit, offset = int(query["limit"]), int(query["offset"])
        window = rows[offset:offset + limit]
        seen = {r["id"] for r in window}
        backfill = [r for r in rows if r.get("pinned") and r["id"] not in seen] if pins_outside else []
        return 200, {"data": [dict(r) for r in window + backfill]}
    return gw


def page_all(rows, limit):
    seen, cursor, rounds = [], None, 0
    with patch.object(bridge, "profile_ids", return_value=["default"]), \
            patch.object(bridge, "key_for", return_value="key"), \
            patch.object(bridge, "gw", side_effect=gateway(rows)), \
            patch.object(bridge, "with_mobile_origins", side_effect=lambda r: r), \
            patch.object(bridge, "NATIVE_INBOX", False):
        while rounds < 50:
            rounds += 1
            page = bridge.all_sessions(limit, cursor)
            seen += [r["id"] for r in page["data"]]
            cursor = page["next"]
            if not cursor:
                break
    return seen, rounds


class PaginationTests(unittest.TestCase):
    def rows(self, count, pinned=()):
        return [{"id": "s%03d" % i, "source": "gui", "last_active": 10_000 - i, "pinned": i in pinned}
                for i in range(count)]

    def test_pin_on_the_last_row_of_a_full_window_does_not_end_the_inbox(self):
        seen, _ = page_all(self.rows(100, pinned={39}), 40)
        self.assertEqual(set(seen), {"s%03d" % i for i in range(100)})

    def test_every_chat_is_listed_once_with_pins_anywhere(self):
        for pinned in ({0}, {39, 40}, {38, 39}, {79}, {99}, {5, 39, 79, 80}):
            seen, _ = page_all(self.rows(100, pinned=pinned), 40)
            self.assertEqual(sorted(set(seen)), ["s%03d" % i for i in range(100)], pinned)
            self.assertEqual(len(seen), len(set(seen)), pinned)

    def test_all_pin_windows_do_not_hide_the_next_unpinned_chat(self):
        for pins in (range(60), range(20, 80), range(40, 96)):
            seen, rounds = page_all(self.rows(100, pinned=set(pins)), 8)
            self.assertEqual(sorted(seen), ["s%03d" % i for i in range(100)])
            self.assertLess(rounds, 50)

    def test_pin_only_window_holds_older_chats_from_other_bots(self):
        sources = {"a": self.rows(3, pinned={0, 1}),
                   "b": [{"id": "older", "last_active": 2, "source": "gui"}]}
        def read(method, pid, path):
            return gateway(sources[pid])(method, pid, path)
        with patch.object(bridge, "profile_ids", return_value=["a", "b"]), patch.object(bridge, "key_for", return_value="key"), \
                patch.object(bridge, "gw", side_effect=read), patch.object(bridge, "with_mobile_origins", side_effect=lambda r: r):
            chats, cursor = [], None
            for _ in range(5):
                page = bridge.all_sessions(2, cursor)
                chats.extend(row["id"] for row in page["data"] if not row.get("pinned"))
                cursor = page["next"]
                if not cursor:
                    break
            self.assertEqual(chats, ["s002", "older"])
            self.assertIsNone(cursor)

    def test_temporarily_unavailable_profile_delivers_pins_once_after_recovery(self):
        serve = gateway(self.rows(5, pinned={4}))
        def read(method, pid, path):
            if pid == "a":
                return 200, {"data": []}
            if read.first:
                read.first = False
                return 503, None
            return serve(method, pid, path)
        read.first = True
        with patch.object(bridge, "profile_ids", return_value=["a", "b"]), patch.object(bridge, "key_for", return_value="key"), \
                patch.object(bridge, "gw", side_effect=read), patch.object(bridge, "with_mobile_origins", side_effect=lambda r: r):
            first = bridge.all_sessions(2, None)
            self.assertIn("b", first["errors"])
            ids = []
            cursor = first["next"]
            for _ in range(6):
                if not cursor:
                    break
                page = bridge.all_sessions(2, cursor)
                ids.extend(row["id"] for row in page["data"])
                cursor = page["next"]
            self.assertIsNone(cursor)
            self.assertEqual(sorted(ids), ["s%03d" % i for i in range(5)])

    def test_paging_ends_when_only_pins_remain(self):
        seen, rounds = page_all(self.rows(45, pinned=set(range(45))), 40)
        self.assertLess(rounds, 5)
        self.assertEqual(len(set(seen)), 45)


class RecoveryTests(unittest.TestCase):
    def test_one_unrecoverable_send_does_not_stop_startup(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            journal = bridge_receipts.Journal(directory)
            with sqlite3.connect(journal.path) as db:
                for name in ("turn-a", "turn-b"):
                    db.execute("INSERT INTO receipts(id, profile, sid, fingerprint, prompt, choice, started) "
                               "VALUES (?,?,?,?,?,?,?)", (name, "default", name, "f", "hi", "{}", time.time()))
            calls = []

            def restored(row, home, journal, restore):
                calls.append(row["id"])
                raise RuntimeError("workspace storage offline")

            with patch.object(bridge_turns, "restored_turn", side_effect=restored), \
                    patch.object(bridge_turns, "get_turn", return_value=None):
                bridge_turns.recover_primary(directory, lambda profile: directory, None)
            self.assertEqual(calls, ["turn-a", "turn-b"])
            self.assertEqual(journal.pending(), [])
            self.assertEqual(json.loads(journal.get("turn-a")["terminal"])["event"], "run.failed")

    def test_a_months_old_offline_send_recovers_its_original_receipt(self):
        import uuid
        submission = uuid.uuid4()
        turn_id = "turn_" + submission.hex
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            journal = bridge_receipts.Journal(directory)
            choice = bridge_turns.clean_choice({})
            fingerprint = bridge_receipts.fingerprint("default", "sid", "hello", choice, None)
            with sqlite3.connect(journal.path) as db:
                db.execute("INSERT INTO receipts(id, profile, sid, fingerprint, choice, started, terminal) "
                           "VALUES (?,?,?,?,?,?,?)", (turn_id, "default", "sid", fingerprint, "{}", time.time() - 90 * 86400,
                                                      '{"event":"run.completed"}'))
            bridge_turns.recover_primary(directory, lambda _: directory, None)
            try:
                recovered = bridge_turns.start_primary("default", directory, "sid", "hello", {}, submission, None,
                                                       directory, lambda: self.fail("retried a completed send"), None)
                self.assertTrue(recovered.done)
                self.assertEqual(recovered.id, turn_id)
            finally:
                with bridge_turns.TURNS_LOCK:
                    bridge_turns.TURNS.pop(turn_id, None)


class Request(bridge.H):
    def __init__(self, path):
        self.command, self.path, self.request_version = "GET", path, "HTTP/1.1"
        self.requestline, self.client_address = "GET %s HTTP/1.1" % path, ("127.0.0.1", 0)
        self.headers, self.wfile, self._headers_buffer = {}, io.BytesIO(), []
        self.close_connection = False

    def log_message(self, *args):
        pass

    def status(self):
        return int(self.wfile.getvalue().split(b" ", 2)[1])


class RequestTests(unittest.TestCase):
    def test_aborted_client_closes_without_a_server_error(self):
        request = Request("/m/sessions")
        with patch.object(bridge.H, "route", side_effect=ConnectionAbortedError), patch.object(bridge, "log") as log:
            request._guarded()
        self.assertTrue(request.close_connection)
        self.assertFalse(request.wfile.getvalue())
        log.assert_not_called()

    def test_a_handler_fault_still_answers(self):
        request = Request("/m/sessions")
        with patch.object(bridge.H, "route", side_effect=RuntimeError("boom")), patch.object(bridge, "log"):
            request._guarded()
        self.assertEqual(request.status(), 500)
        self.assertTrue(request.close_connection)
        self.assertNotIn(b"boom", request.wfile.getvalue())

    def test_a_handler_fault_logs_where_it_happened(self):
        """bridge.log said only "Unhandled KeyError on GET /m/health": no line, no key, nothing to fix from."""
        request = Request("/m/health")

        def health():
            return {}["phase"]

        with patch.object(bridge, "health", health), patch.object(bridge.H, "authed", return_value=True), \
                patch.object(bridge, "log") as log:
            request.device_claims = {"did": "d"}
            request._guarded()
        self.assertEqual(request.status(), 500)
        line = " ".join(str(c.args[0]) for c in log.call_args_list)
        self.assertIn("Unhandled KeyError on GET /m/health", line)
        self.assertIn("'phase'", line)
        self.assertIn("test_hardening.py:", line)
        self.assertIn("in health", line)
        self.assertIn("hermes_mobile_bridge.py:", line)  # the bridge frame that called into it
        self.assertIn("in route", line)

    def test_a_fault_after_the_reply_started_writes_nothing_more(self):
        request = Request("/m/sessions")

        def route(self):
            self.send(200, {"ok": True})
            raise RuntimeError("late")

        with patch.object(bridge.H, "route", route), patch.object(bridge, "log"):
            request._guarded()
        self.assertEqual(request.wfile.getvalue().count(b"HTTP/1.1"), 1)
        self.assertEqual(request.status(), 200)

    def test_limit_is_bounded_and_tolerates_garbage(self):
        self.assertEqual(bridge._bounded_int("abc", 40, 1, 100), 40)
        self.assertEqual(bridge._bounded_int(None, 40, 1, 100), 40)
        self.assertEqual(bridge._bounded_int("0", 40, 1, 100), 1)
        self.assertEqual(bridge._bounded_int("999", 40, 1, 100), 100)

    def test_truncated_body_cannot_be_dispatched(self):
        request = Request("/m/login")
        request.connection = Mock()
        request.rfile = io.BytesIO(b"{}")
        request.headers["Content-Length"] = "15"
        self.assertFalse(request._read_body())
        self.assertTrue(request.close_connection)
        self.assertEqual(request.status(), 400)

    def test_stale_or_malformed_cursor_starts_again(self):
        for invalid in ([], 123, {"default": -1}, {"_done": "default"}, {"_pin_runs": {"default": "two"}}):
            with patch.object(bridge, "profile_ids", return_value=[]):
                page = bridge.all_sessions(10, bridge._cursor_encode(invalid))
            self.assertTrue(page["reset"])
            self.assertIsNone(page["next"])

    def test_disconnected_upstream_still_answers_the_phone(self):
        for err in (ConnectionResetError(), bridge.http.client.IncompleteRead(b"")):
            request = Request("/m/p/default/api/sessions/session/messages")
            with patch.object(bridge, "key_for", return_value="fixture"), patch.object(bridge.http.client, "HTTPConnection") as conn:
                conn.return_value.getresponse.return_value.read.side_effect = err
                request.proxy(request.path, "")
            self.assertEqual(request.status(), 502)
            conn.return_value.close.assert_called_once()

    def test_login_without_a_readable_config_has_no_credentials(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(bridge, "HERMES", Path(tmp)):
            self.assertFalse(any(bridge.bridge_dashboard_auth.credentials(Path(tmp)).values()))

    def hashed(self, password, n=2 ** 14):
        import base64, hashlib
        salt = b"0123456789abcdef"
        digest = hashlib.scrypt(password.encode(), salt=salt, n=n, r=8, p=1, dklen=32, maxmem=2 ** 26)
        return "scrypt$%d$8$1$%s$%s" % (n, base64.b64encode(salt).decode(), base64.b64encode(digest).decode())

    def login(self, home, username, password):
        request = Request("/m/login")
        request.command = "POST"
        request.json_body = lambda: {"username": username, "password": password, "device": "iPhone"}
        with patch.object(bridge, "HERMES", home), patch.object(bridge.time, "sleep", lambda s: None), \
                patch.object(bridge, "make_token", return_value="token"), patch.object(bridge, "FAILS", {}):
            request.login()
        return request.status()

    def test_sign_in_works_when_hermes_keeps_only_a_password_hash(self):
        """Hermes recommends storing the dashboard password as a hash. Password sign-in from the phone used to
        need the plain text, so following that advice locked the phone out of sign-in by password."""
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            (home / "config.yaml").write_text(
                "dashboard:\n  basic_auth:\n    password: ''\n    password_hash: '%s'\n    username: admin\n"
                "  public_url: https://mac.example\nmodel:\n  default: x\n" % self.hashed("correct horse"))
            with patch.object(bridge, "HERMES", home):
                self.assertEqual("admin", bridge.bridge_dashboard_auth.credentials(home)["username"])
            self.assertEqual(200, self.login(home, "admin", "correct horse"))
            self.assertEqual(401, self.login(home, "admin", "wrong horse"))
            with patch.object(bridge, "scrypt_matches", wraps=bridge.scrypt_matches) as verify:
                self.assertEqual(401, self.login(home, "root", "correct horse"))
                verify.assert_called_once()
            self.assertEqual(401, self.login(home, "admin", ""))

    def test_hermes_env_file_wins_over_config_like_it_does_in_hermes(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            (home / "config.yaml").write_text("dashboard:\n  basic_auth:\n    password: old\n    username: admin\n")
            self.assertEqual(200, self.login(home, "admin", "old"))
            (home / ".env").write_text("OTHER=1\nHERMES_DASHBOARD_BASIC_AUTH_PASSWORD=\n"
                                       "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH='%s'\n" % self.hashed("from env"))
            bridge._MTIME_CACHE.clear()
            # A blank value in .env is unset, and Hermes checks a hash before a plain password from config.yaml:
            # the dashboard accepts "from env" here, so the phone must too.
            self.assertEqual(200, self.login(home, "admin", "from env"))
            self.assertEqual(401, self.login(home, "admin", "old"))
            (home / "config.yaml").write_text("dashboard:\n  basic_auth:\n    password: ''\n    username: admin\n")
            self.assertEqual(200, self.login(home, "admin", "from env"))
            self.assertEqual(401, self.login(home, "admin", "old"))

    def test_password_precedence_matches_the_hermes_dashboard(self):
        """Hermes's basic auth checks one credential: a plain password from .env, else a password_hash from
        either place, else the plain password in config.yaml. The phone used to prefer any plain password, so
        a stale one left next to a newer hash signed in from the phone but not on the dashboard."""
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            (home / "config.yaml").write_text("dashboard:\n  basic_auth:\n    username: admin\n    password: stale\n"
                                              "    password_hash: '%s'\n" % self.hashed("current"))
            self.assertEqual(200, self.login(home, "admin", "current"))
            self.assertEqual(401, self.login(home, "admin", "stale"))
            (home / ".env").write_text("HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=rotated\n")
            self.assertEqual(200, self.login(home, "admin", "rotated"))
            self.assertEqual(401, self.login(home, "admin", "current"))

    def test_yaml_scalars_that_are_not_strings_are_their_text(self):
        """`password: 2468` loads as an int. Hermes uses its text and the dashboard accepts it; the phone used to
        drop any value that was not a string, so a numeric password could never sign in from the phone."""
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            (home / "config.yaml").write_text("dashboard:\n  basic_auth:\n    username: 1001\n    password: 2468\n")
            self.assertEqual(200, self.login(home, "1001", "2468"))
            self.assertEqual(401, self.login(home, "1001", "2469"))

    def test_dotenv_passwords_are_literal_strings(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            (home / "config.yaml").write_text("dashboard:\n  basic_auth:\n    username: admin\n    password: stale\n")
            for secret in ("!fixture", "*literal", "[value]", "null", "~", "a#b", "a'b"):
                (home / ".env").write_text("HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=" + secret)
                self.assertEqual(200, self.login(home, "admin", secret))
                self.assertEqual(401, self.login(home, "admin", "stale"))

    def test_blank_yaml_password_and_unterminated_final_line(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            (home / "config.yaml").write_text(
                "dashboard:\n  basic_auth:\n    password:\n    password_hash: %s\n    username: admin" % self.hashed("valid"))
            self.assertEqual(200, self.login(home, "admin", "valid"))
            (home / "config.yaml").write_text("dashboard:\n  basic_auth:\n    username:\n    password: valid")
            self.assertEqual(401, self.login(home, "", "valid"))

    def test_dashboard_yaml_comments_indentation_and_quoted_password(self):
        import bridge_dashboard_auth as auth
        text = "dashboard:\n basic_auth:\n# comment\n\n  username: admin # owner\n  password: 'ab#cd' # secret\n"
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            (home / "config.yaml").write_text(text)
            self.assertEqual("ab#cd", auth.credentials(home)["password"])
            self.assertEqual("admin", auth._fallback(text)["username"])
            self.assertEqual("ab#cd", auth._fallback(text)["password"])

    def test_a_mangled_hash_never_matches(self):
        good = self.hashed("pw")
        self.assertTrue(bridge.scrypt_matches("pw", good))
        for bad in ("", "pw", "scrypt$16384$8$1$only-four", good.replace("scrypt", "bcrypt"), good.replace("$16384$", "$16383$"),
                    good.replace("$16384$", "$%d$" % 2 ** 30), good.rsplit("$", 1)[0] + "$", good + "!", None, 7):
            self.assertFalse(bridge.scrypt_matches("pw", bad), repr(bad)[:40])


if __name__ == "__main__":
    unittest.main()
