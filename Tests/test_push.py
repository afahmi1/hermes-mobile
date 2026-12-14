"""APNs push: token storage, the push decision, payload and collapse id, ES256 JWT, and dead-token cleanup.
No network: the HTTP/2 sender is replaced, and the signing key is a throwaway P-256 key made by openssl."""
import asyncio
import base64
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from contextlib import closing
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "Bridge"), str(ROOT / "Status"), str(ROOT / "Tests")]

import bridge_devices
import bridge_push

try:
    import bridge_turns
except Exception:  # needs Hermes's venv
    bridge_turns = None

TOKEN = "ab" * 32
ACCOUNT = "9f" * 32


def unb64(text):
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def make_key(directory):
    path = Path(directory) / "AuthKey_TEST.p8"
    subprocess.run(["openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", str(path)],
                   check=True, capture_output=True)
    return path


class FakeTurn:
    count = 0

    def __init__(self, device="dev1"):
        FakeTurn.count += 1
        self.cond = threading.RLock()
        self.device_id, self.watchers, self.alerted, self.notified = device, {}, set(), False
        self.profile, self.sid, self.id = "frostbyte", "session-1", "turn_%d" % FakeTurn.count


class Store(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.devices = bridge_devices.Devices(Path(self.dir.name))

    def grant(self, did, expires=None):
        self.devices.issue({"did": did, "dev": "Phone", "issued": int(time.time()),
                            "exp": expires or int(time.time()) + 3600, "method": "local"})

    def test_store_replace_and_move(self):
        self.grant("a"); self.grant("b")
        self.devices.set_push_token("a", TOKEN, "sandbox", ACCOUNT)
        self.devices.set_push_token("a", "cd" * 32, "production", ACCOUNT)
        self.assertEqual([("cd" * 32, "production")], [(r["token"], r["env"]) for r in self.devices.push_targets("a")])
        self.devices.set_push_token("b", "cd" * 32, "production", ACCOUNT)  # the token moved grants
        self.assertEqual([], self.devices.push_targets("a"))
        self.assertEqual(["b"], [r["device_id"] for r in self.devices.push_targets()])

    def test_revoked_and_expired_grants_lose_tokens(self):
        self.grant("a"); self.grant("b")
        self.devices.set_push_token("a", TOKEN, "sandbox", ACCOUNT)
        self.devices.set_push_token("b", "cd" * 32, "sandbox", ACCOUNT)
        self.devices.revoke("a")
        self.assertEqual(["b"], [r["device_id"] for r in self.devices.push_targets()])
        with closing(self.devices.connect()) as db, db:
            self.assertEqual(0, db.execute("SELECT COUNT(*) FROM push_tokens WHERE device_id='a'").fetchone()[0])
            db.execute("UPDATE devices SET expires=1 WHERE id='b'")
        self.assertEqual([], self.devices.push_targets())
        with closing(self.devices.connect()) as db, db:
            self.assertEqual(0, db.execute("SELECT COUNT(*) FROM push_tokens").fetchone()[0])

    def test_late_registration_cannot_restore_a_revoked_grant_or_move_a_live_token(self):
        self.grant("a"); self.grant("b")
        self.devices.set_push_token("a", TOKEN, "production", ACCOUNT)
        self.devices.revoke("a")
        self.devices.set_push_token("b", TOKEN, "production", ACCOUNT)
        self.assertFalse(self.devices.set_push_token("a", TOKEN, "production", ACCOUNT, relay={"id": "route"}))
        self.assertFalse(self.devices.has_push_token("a"))
        self.assertEqual([TOKEN], [row["token"] for row in self.devices.push_targets("b")])

    def test_issue_purges_orphans(self):
        self.grant("old", expires=int(time.time()) + 1)
        self.devices.set_push_token("old", TOKEN, "sandbox", ACCOUNT)
        with closing(self.devices.connect()) as db, db:
            db.execute("UPDATE devices SET expires=1 WHERE id='old'")
        self.grant("new")
        with closing(self.devices.connect()) as db, db:
            self.assertEqual(0, db.execute("SELECT COUNT(*) FROM push_tokens").fetchone()[0])

    def test_phone_reported_topic_is_stored_and_env_can_move(self):
        self.grant("a")
        self.devices.set_push_token("a", TOKEN, "production", ACCOUNT, "com.phone.app")
        self.assertEqual("com.phone.app", self.devices.push_targets("a")[0]["topic"])
        self.devices.set_push_env(TOKEN, "sandbox")
        self.assertEqual("sandbox", self.devices.push_targets("a")[0]["env"])
        self.devices.set_push_token("a", TOKEN, "sandbox", ACCOUNT)  # an older build: no topic, the setting applies
        self.assertIsNone(self.devices.push_targets("a")[0]["topic"])

    def test_prefs_and_unread_chats(self):
        self.grant("a")
        self.assertEqual({}, self.devices.push_prefs("a"))
        self.devices.set_push_prefs("a", {"replies": False, "tasks": True})
        self.assertEqual({"replies": False, "tasks": True}, self.devices.push_prefs("a"))
        self.assertEqual(1, self.devices.mark_unread("bot/s1", now=1000))
        self.assertEqual(1, self.devices.mark_unread("bot/s1", now=1001))  # the same chat counts once
        self.assertEqual(2, self.devices.mark_unread("bot/s2", now=1002))
        self.assertEqual((1, True), self.devices.mark_read("bot/s1"))
        self.assertEqual((1, False), self.devices.mark_read("bot/never"))
        self.assertEqual(0, self.devices.unread(now=1002 + 8 * 86400))  # a week-old unread chat stops counting
        self.devices.revoke("a")
        self.assertEqual({}, self.devices.push_prefs("a"))

    def test_registry_from_before_topics_gains_the_column(self):
        import sqlite3
        old = Path(self.dir.name) / "old"
        old.mkdir()
        with closing(sqlite3.connect(old / "devices.sqlite3")) as db, db:  # the schema the live bridge has today
            db.executescript("""
                CREATE TABLE devices (id TEXT PRIMARY KEY, name TEXT NOT NULL, issued INTEGER NOT NULL,
                    expires INTEGER NOT NULL, method TEXT NOT NULL, revoked INTEGER NOT NULL DEFAULT 0);
                CREATE TABLE pairing (digest BLOB PRIMARY KEY, expires INTEGER NOT NULL);
                CREATE TABLE push_tokens (device_id TEXT PRIMARY KEY, token TEXT NOT NULL, env TEXT NOT NULL,
                    account TEXT NOT NULL, updated INTEGER NOT NULL);""")
            db.execute("INSERT INTO devices VALUES ('a', 'Phone', 0, ?, 'legacy', 0)", (int(time.time()) + 3600,))
            db.execute("INSERT INTO push_tokens VALUES ('a', ?, 'production', ?, 0)", (TOKEN, ACCOUNT))
        summary = bridge_devices.push_summary(old)  # read-only: works on the old schema, changes nothing
        self.assertEqual({"phones": 1, "envs": {"production": 1}, "own_topic": 0}, summary)
        with closing(sqlite3.connect(old / "devices.sqlite3")) as db, db:
            self.assertNotIn("topic", {r[1] for r in db.execute("PRAGMA table_info(push_tokens)")})
        migrated = bridge_devices.Devices(old)
        self.assertEqual([(TOKEN, None)], [(r["token"], r["topic"]) for r in migrated.push_targets()])
        migrated.set_push_token("a", TOKEN, "production", ACCOUNT, "com.phone.app")
        self.assertEqual(1, bridge_devices.push_summary(old)["own_topic"])


def alert(kind="reply", chat="frostbyte/session-1", session="session-1", key="k1"):
    return bridge_push.Alert(kind, "frostbyte", session, chat, "Plate J", "Frost", "Done.", key, "local")


class Decision(unittest.TestCase):
    def test_rule(self):
        a = alert()
        self.assertEqual((True, "the app is not on screen"), bridge_push.decide(a, {}, False, None))
        self.assertEqual((False, "the chat is on screen"), bridge_push.decide(a, {}, True, a.chat))
        self.assertEqual((True, "the app is open on another screen"), bridge_push.decide(a, {}, True, "frostbyte/other"))
        self.assertTrue(bridge_push.decide(a, {}, True, None)[0])  # the inbox or Settings: nothing shows it
        self.assertEqual((False, "replies are off on this device"), bridge_push.decide(a, {"replies": False}, False, None))
        self.assertTrue(bridge_push.decide(a, {"failures": False}, False, None)[0])  # another category

    def test_every_kind_has_a_category_copy_and_expiry(self):
        for kind, category in bridge_push.KIND_CATEGORY.items():
            self.assertIn(category, bridge_push.CATEGORIES)
            self.assertIn(kind, bridge_push.FALLBACK)
            self.assertIn(kind, bridge_push.EXPIRY)
            self.assertTrue(bridge_push.subtitle_for(kind, "Frost").startswith("Frost"))
        self.assertEqual(["approval", "question"], sorted(bridge_push.TIME_SENSITIVE))


class Wire(unittest.TestCase):
    def test_collapse_id_matches_swift_identifier(self):
        ident = bridge_push.destination_identifier("acc", "bot", "ses")
        self.assertEqual("3:acc3:bot3:ses", ident)
        self.assertEqual("2:é1:b1:s", bridge_push.destination_identifier("é", "b", "s"))  # utf-8 byte counts
        # Same vectors as Tests/ReplyDestinationTests.swift: the phone must compute the identical id.
        self.assertEqual("3b1043bc7d2eb559cf842dd27e8ac766", bridge_push.collapse_id("acc", "bot", "ses"))
        self.assertEqual("c6ebd2da4a683766293d4142060abb68", bridge_push.collapse_id("é", "b", "s"))
        cid = bridge_push.collapse_id(ACCOUNT, "frostbyte", "session-1")
        self.assertEqual(hashlib.sha256(bridge_push.destination_identifier(ACCOUNT, "frostbyte", "session-1").encode()).hexdigest()[:32], cid)
        self.assertLessEqual(len(cid.encode()), 64)

    def test_each_event_has_its_own_collapse_id(self):
        # One id per chat made a second reply silently replace the first: events now stack in the chat's thread.
        one = bridge_push.collapse_id(ACCOUNT, "frostbyte", "s1", "msg:1")
        self.assertNotEqual(one, bridge_push.collapse_id(ACCOUNT, "frostbyte", "s1", "msg:2"))
        self.assertNotEqual(one, bridge_push.collapse_id(ACCOUNT, "frostbyte", "s1"))
        self.assertEqual(one, bridge_push.collapse_id(ACCOUNT, "frostbyte", "s1", "msg:1"))  # a retry replaces itself
        self.assertEqual(32, len(one))

    def test_payload_names_the_chat_and_says_what_happened(self):
        body = bridge_push.alert_payload(alert(), ACCOUNT, badge=3)
        aps = body["aps"]
        self.assertEqual({"title": "Plate J", "subtitle": "Frost", "body": "Done."}, aps["alert"])
        self.assertEqual((ACCOUNT, "frostbyte", "session-1", "reply"),
                         (body["account"], body["profile"], body["session"], body["kind"]))
        self.assertEqual(bridge_push.destination_identifier(ACCOUNT, "frostbyte", "session-1"), aps["thread-id"])
        self.assertEqual((3, "active", "default", "reply"), (aps["badge"], aps["interruption-level"], aps["sound"],
                                                              aps["category"]))
        self.assertNotIn("badge", bridge_push.alert_payload(alert(), ACCOUNT)["aps"])
        asks = bridge_push.alert_payload(alert("approval"), ACCOUNT)["aps"]
        self.assertEqual(("time-sensitive", 1.0), (asks["interruption-level"], asks["relevance-score"]))
        long = bridge_push.Alert("reply", "p", "s", "p/s", "T" * 300, "S", "B" * 900, "k")
        shown = bridge_push.alert_payload(long, ACCOUNT)["aps"]["alert"]
        self.assertLessEqual(len(shown["title"]), bridge_push.TITLE_LIMIT)
        self.assertLessEqual(len(shown["body"]), bridge_push.BODY_LIMIT)
        self.assertLess(len(json.dumps(bridge_push.alert_payload(long, ACCOUNT, 99)).encode()), 4096)  # APNs limit

    def test_trimming_never_splits_an_emoji(self):
        family, flag, thumbs = "\U0001F468\u200d\U0001F469\u200d\U0001F467", "\U0001F1FA\U0001F1F8", "\U0001F44D\U0001F3FD"
        indicators = "".join(chr(c) for c in range(0x1F1E6, 0x1F200))
        for tail in (family, flag, thumbs, "e\u0301", "\u2764\ufe0f"):
            for pad in range(0, 12):
                text = "x" * (20 - pad) + tail * 4
                cut = bridge_push.short(text, 22).removesuffix("\u2026")
                self.assertTrue(text.startswith(cut))
                rest = text[len(cut):]
                # The cut lands on a boundary: what follows starts a whole character, never a joiner or half a flag.
                self.assertFalse(rest and bridge_push._joins_previous(rest[0]), (tail, pad, cut))
                self.assertFalse(cut.endswith("\u200d"))
                self.assertEqual((len(cut) - len(cut.rstrip(indicators))) % 2, 0)

    def test_test_payload_opens_no_chat(self):
        body = bridge_push.test_payload("Prometheus")
        self.assertEqual({"aps"}, set(body))  # no account/profile/session: a tap only brings the app forward
        self.assertEqual("Push notifications from your Mac work.", body["aps"]["alert"]["body"])

    def test_first_line_is_plain_text(self):
        f = bridge_push.first_line
        self.assertEqual("Build 73 is in TestFlight, processed.",
                         f("\n\n**Build 73** is in TestFlight, processed."))
        self.assertEqual("Results", f("## Results\n\nall green"))
        self.assertEqual("Fixed the scroller.", f("```swift\nlet x = 1\n```\n- Fixed the `scroller`."))
        self.assertEqual("See the docs", f("[See the docs](https://x.y)"))
        self.assertEqual("real words", f("| a | b |\n|---|---|\n> real words"))
        self.assertIsNone(f(""))
        self.assertIsNone(f(None))
        self.assertIsNone(f("```\nonly code\n```"))
        self.assertTrue(f("x" * 500).endswith("…"))
        self.assertEqual(bridge_push.BODY_LIMIT, len(f("x" * 500)))


@unittest.skipUnless(shutil.which("openssl"), "openssl needed to make a throwaway key")
class Jwt(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.key = make_key(self.dir.name)
        pub = subprocess.run(["openssl", "pkey", "-in", str(self.key), "-pubout"], check=True, capture_output=True).stdout
        self.pub = Path(self.dir.name) / "pub.pem"
        self.pub.write_bytes(pub)

    def check(self, token):
        head, claims, sig = token.split(".")
        self.assertEqual({"alg": "ES256", "kid": "KEYID12345"}, json.loads(unb64(head)))
        self.assertEqual({"iss": "TEAMID1234", "iat": 1700000000}, json.loads(unb64(claims)))
        raw = unb64(sig)
        self.assertEqual(64, len(raw))
        def der(value):
            magnitude = value.lstrip(b"\x00") or b"\x00"
            return b"\x00" + magnitude if magnitude[0] & 0x80 else magnitude

        self.assertEqual(b"\x00\x80", der(b"\x00\x80"))
        r, s = der(raw[:32]), der(raw[32:])
        body = b"\x02" + bytes([len(r)]) + r + b"\x02" + bytes([len(s)]) + s
        signature, signed = b"\x30" + bytes([len(body)]) + body, ("%s.%s" % (head, claims)).encode()
        try:
            # Verified in-process when possible: the openssl CLI changes under Homebrew (4.1 refuses this dgst call).
            from cryptography.hazmat.primitives import hashes, serialization
            from cryptography.hazmat.primitives.asymmetric import ec
        except ImportError:
            sigfile = Path(self.dir.name) / "sig.der"
            sigfile.write_bytes(signature)
            message = Path(self.dir.name) / "msg"
            message.write_bytes(signed)
            done = subprocess.run(["openssl", "dgst", "-sha256", "-verify", str(self.pub), "-signature", str(sigfile),
                                   str(message)], capture_output=True)
            self.assertEqual(0, done.returncode, done.stdout + done.stderr)
            return
        key = serialization.load_pem_public_key(Path(self.pub).read_bytes())
        key.verify(signature, signed, ec.ECDSA(hashes.SHA256()))  # raises InvalidSignature on a bad JWT

    def test_signed_with_cryptography_or_default(self):
        self.check(bridge_push.make_jwt(str(self.key), "KEYID12345", "TEAMID1234", 1700000000))

    def test_signed_with_openssl_fallback(self):
        self.check(bridge_push.make_jwt(str(self.key), "KEYID12345", "TEAMID1234", 1700000000, bridge_push._sign_openssl))

    def test_der_conversion_pads_short_integers(self):
        der = bytes([0x30, 0x08, 0x02, 0x02, 0x00, 0xFF, 0x02, 0x02, 0x01, 0x02])
        self.assertEqual((255).to_bytes(32, "big") + (258).to_bytes(32, "big"), bridge_push._der_to_raw(der))


class Delivery(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.devices = bridge_devices.Devices(Path(self.dir.name))
        self.devices.issue({"did": "dev1", "dev": "Phone", "issued": 0, "exp": int(time.time()) + 3600, "method": "local"})
        self.devices.set_push_token("dev1", TOKEN, "sandbox", ACCOUNT)
        self.sent, self.logs, self.answer = [], [], (200, "")
        self.config = bridge_push.Config("/nonexistent.p8", "KEYID12345", "TEAMID1234", "com.example.app")
        self.clock = [1000.0]
        self.signs = []

        def send(url, headers, body):
            self.sent.append((url, headers, json.loads(body)))
            return self.answer

        def sign(key, message):
            self.signs.append(message)
            return b"\x01" * 64

        self.journal = Path(self.dir.name) / "push" / "log.jsonl"
        self.pusher = bridge_push.Pusher(self.devices, config=lambda: self.config, title=lambda p: "Frost", send=send,
                                         sign=sign, clock=lambda: self.clock[0], log=self.logs.append, inline=True,
                                         journal=self.journal, chat_title=lambda p, s: "Plate J")

    def add_ipad(self):
        self.devices.issue({"did": "dev2", "dev": "iPad", "issued": 0, "exp": int(time.time()) + 3600, "method": "local"})
        self.devices.set_push_token("dev2", "cd" * 32, "production", ACCOUNT)

    def test_relay_queue_and_older_phone_local_feed_coexist(self):
        from unittest.mock import patch
        self.config = bridge_push.relay.RelayConfig("https://relay.example")
        self.add_ipad()
        grant = {"id": "hash", "send": "credential", "publicKey": "public"}
        self.devices.set_push_token("dev1", TOKEN, "sandbox", ACCOUNT, relay=grant)
        with patch.object(bridge_push.relay, "send", return_value=202) as send:
            self.pusher.announce_soon(alert(kind="question"))
        self.assertEqual(1, send.call_count)
        url, registration, payload, urgent = send.call_args.args
        self.assertEqual((self.config.url, grant, True), (url, registration, urgent))
        self.assertEqual(send.call_args.kwargs["ttl"], bridge_push.EXPIRY["question"])
        self.assertEqual("time-sensitive", payload["aps"]["interruption-level"])
        self.assertEqual(1, payload["aps"]["badge"])
        self.assertEqual([], self.pusher.local_events("dev1", 0)[1])
        self.assertEqual(1, len(self.pusher.local_events("dev2", 0)[1]))

    def test_relay_quota_failure_keeps_an_approval_for_the_next_open(self):
        from unittest.mock import patch
        self.config = bridge_push.relay.RelayConfig("https://relay.example")
        self.devices.set_push_token("dev1", TOKEN, "sandbox", ACCOUNT, relay={"id": "route"})
        with patch.object(bridge_push.relay, "send", return_value=429):
            self.pusher.announce_soon(alert(kind="approval"))
            self.clock[0] += 180
            self.pusher.resume_pending()
        cursor, events = self.pusher.local_events("dev1", None)
        self.assertEqual(["approval"], [e["kind"] for e in events])
        self.assertFalse(self.pusher.local_events("dev1", cursor)[1])
        self.assertFalse(self.pusher.local_events("another-phone", 0)[1])

    def test_queued_relay_event_falls_back_if_its_active_phone_loses_registration(self):
        from unittest.mock import patch
        self.config = bridge_push.relay.RelayConfig("https://relay.example")
        self.add_ipad()
        self.devices.set_push_token("dev1", TOKEN, "sandbox", ACCOUNT, relay={"id": "route"})
        with patch.object(bridge_push.relay, "send", return_value=202) as send:
            self.pusher.announce_soon(alert(kind="question"))
            self.devices.clear_push_token("dev1")
            self.clock[0] += 2
            self.pusher.resume_pending()
        self.assertEqual(send.call_count, 1)
        for device in ("dev1", "dev2"):
            self.assertEqual([event["kind"] for event in self.pusher.local_events(device, 0)[1]], ["question"])

    def test_relay_retry_uses_original_deadline_and_handles_headerless_http_error(self):
        import urllib.error
        from unittest.mock import patch
        self.config = bridge_push.relay.RelayConfig("https://relay.example")
        self.devices.set_push_token("dev1", TOKEN, "sandbox", ACCOUNT, relay={"id": "route"})
        headerless = urllib.error.HTTPError(self.config.url, 403, "", None, None)
        with patch.object(bridge_push.relay, "send", side_effect=[headerless, 202]) as send:
            self.pusher.announce_soon(alert(kind="approval"))
            self.clock[0] += 60
            self.pusher.resume_pending()
        self.assertTrue(self.devices.has_push_token("dev1"))
        ttl = bridge_push.EXPIRY["approval"]
        self.assertEqual([call.kwargs["ttl"] for call in send.call_args_list], [ttl, ttl - 60])

    def test_reply_pushes_with_the_chat_title_and_first_line(self):
        turn = FakeTurn()
        turn.started = self.clock[0] - 125
        self.pusher.notify(turn, "run.completed", {"output": "## Done\n\nAll **green**."})
        self.assertEqual(1, len(self.sent))
        url, headers, body = self.sent[0]
        self.assertEqual("https://api.sandbox.push.apple.com/3/device/" + TOKEN, url)
        self.assertEqual(("com.example.app", "alert", "10"),
                         (headers["apns-topic"], headers["apns-push-type"], headers["apns-priority"]))
        self.assertEqual(str(int(self.clock[0]) + 24 * 3600), headers["apns-expiration"])
        self.assertTrue(headers["authorization"].startswith("bearer "))
        self.assertEqual({"title": "Plate J", "subtitle": "Frost · finished after 2 min", "body": "Done"},
                         body["aps"]["alert"])
        self.assertEqual(("session-1", "reply", 1), (body["session"], body["kind"], body["aps"]["badge"]))

    def test_no_output_falls_back_to_generic_words(self):
        self.pusher.notify(FakeTurn(), "run.completed", {"output": ""})
        self.pusher.notify(FakeTurn(), "run.failed", {"error": "Hermes went quiet for 30 minutes; check the chat."})
        self.assertEqual(["Your reply is ready.", "Hermes went quiet for 30 minutes; check the chat."],
                         [s[2]["aps"]["alert"]["body"] for s in self.sent])
        self.assertEqual("Frost could not finish", self.sent[1][2]["aps"]["alert"]["subtitle"])

    def test_a_reply_that_says_nothing_is_not_pushed(self):
        self.pusher.notify(FakeTurn(), "run.completed", {"output": "[SILENT]"})
        self.assertEqual([], self.sent)
        self.assertEqual(0, self.pusher.badge())
        self.assertEqual("skipped", bridge_push.recent_decisions(self.journal)[-1]["outcome"])

    def test_a_follow_up_in_the_same_chat_arrives_quietly(self):
        # A reply, then the background result that lands seconds later: one buzz, both visible.
        self.pusher.notify(FakeTurn(), "run.completed", {"output": "Plate B is printing."})
        self.clock[0] += 11
        self.pusher.announce(bridge_push.Alert("task", "frostbyte", "session-1", "frostbyte/session-1", "Plate J",
                                               "Frost · background task finished", "Plate B finished.", "bg:9"))
        first, second = self.sent[0][2]["aps"], self.sent[1][2]["aps"]
        self.assertEqual(("default", "active"), (first.get("sound"), first["interruption-level"]))
        self.assertEqual((None, "passive"), (second.get("sound"), second["interruption-level"]))
        self.assertEqual(1, second["badge"])
        self.assertIn("quietly", bridge_push.recent_decisions(self.journal)[-1]["reason"])
        # An approval always breaks through, and a later reply makes a sound again.
        self.pusher.notify(FakeTurn(), "approval.request", {"description": "Run rm -rf build?", "request_id": "r1"})
        self.assertEqual(("default", "time-sensitive"),
                         (self.sent[2][2]["aps"].get("sound"), self.sent[2][2]["aps"]["interruption-level"]))
        self.clock[0] += bridge_push.FOLLOW_UP_QUIET
        self.pusher.notify(FakeTurn(), "run.completed", {"output": "Done."})
        self.assertEqual("default", self.sent[3][2]["aps"].get("sound"))

    def trailing(self, kind="task", key="bg:1"):
        return bridge_push.Alert(kind, "frostbyte", "session-1", "frostbyte/session-1", "Plate J", "Frost", "News.", key)

    def sounds(self):
        return [s[2]["aps"].get("sound") for s in self.sent]

    def test_the_answer_to_a_message_sent_after_the_last_buzz_sounds(self):
        # Reply 1 buzzes. The person asks a follow-up 20 s later; its answer 40 s after that is what they wait for.
        self.pusher.notify(FakeTurn(), "run.completed", {"output": "First answer."})
        self.clock[0] += 20
        asked = FakeTurn()
        asked.started = self.clock[0]
        self.clock[0] += 40
        self.pusher.notify(asked, "run.completed", {"output": "Second answer."})
        self.assertEqual(["default", "default"], self.sounds())

    def test_answer_after_background_buzz_still_sounds(self):
        turn = FakeTurn()
        turn.started = self.clock[0]
        self.clock[0] += 10
        self.pusher.announce(self.trailing())
        self.clock[0] += 10
        self.pusher.notify(turn, "run.completed", {})
        self.assertEqual(["default", "default"], self.sounds())

    def test_a_failure_always_sounds(self):
        self.pusher.notify(FakeTurn(), "run.completed", {"output": "Started the print."})
        self.clock[0] += 15
        self.pusher.announce(self.trailing("failure", "msg:7"))
        self.assertEqual(["default", "default"], self.sounds())

    def test_opening_the_chat_makes_the_next_alert_sound(self):
        self.pusher.notify(FakeTurn(), "run.completed", {"output": "Done."})
        self.clock[0] += 10
        self.pusher.read("frostbyte", "session-1")  # they opened it: what comes next is news again
        self.pusher.announce(self.trailing(key="bg:1"))
        self.clock[0] += 10
        self.pusher.announce(self.trailing(key="bg:2"))  # still trailing the one just heard
        self.assertEqual(["default", "default", None], self.sounds())
        # A phone that was showing the chat hid the alert itself, so its report clears the window too.
        self.pusher.presence("dev1", away=False, visible=("frostbyte", "session-1"))
        self.clock[0] += bridge_push.FOREGROUND_TTL + 1
        self.pusher.announce(self.trailing(key="bg:3"))
        self.assertEqual("default", self.sounds()[-1])

    def test_quiet_is_decided_per_phone(self):
        self.add_ipad()
        self.devices.set_push_prefs("dev2", {"replies": False})
        self.pusher.notify(FakeTurn(), "run.completed", {"output": "Done."})  # the iPhone buzzes, the iPad doesn't
        self.clock[0] += 10
        self.pusher.announce(self.trailing())
        by_device = {s[0].rsplit("/", 1)[1]: s[2]["aps"].get("sound") for s in self.sent[1:]}
        self.assertEqual({TOKEN: None, "cd" * 32: "default"}, by_device)

    def test_a_queued_alert_keeps_when_it_was_asked(self):
        # Every alert goes through the durable queue and is rebuilt from its saved payload before it is sent.
        saved = []
        real = self.devices.queue_push
        self.devices.queue_push = lambda key, payload, *rest: (saved.append(json.loads(payload)), real(key, payload, *rest))[1]
        turn = FakeTurn()
        turn.started = self.clock[0] - 30
        self.pusher.notify(turn, "run.completed", {"output": "Done."})
        self.assertEqual(turn.started, saved[0]["asked_at"])
        self.assertEqual(turn.started, bridge_push.Alert(**saved[0]).asked_at)
        self.assertEqual(1, len(self.sent))

    def test_an_attached_stream_no_longer_holds_a_push_back(self):
        # The old rule trusted an open SSE socket as "watching". iOS keeps that socket open for minutes after it
        # suspends the app, so most finished replies never pushed.
        turn = FakeTurn()
        turn.watchers["dev1"] = 1
        self.pusher.notify(turn, "run.completed", {})
        self.assertEqual(1, len(self.sent))

    def test_on_screen_chat_is_suppressed_other_chats_push(self):
        self.pusher.presence("dev1", False, visible=("frostbyte", "session-1"))
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual([], self.sent)
        other = FakeTurn()
        other.sid = "session-2"
        self.pusher.notify(other, "run.completed", {})
        self.assertEqual(["session-2"], [s[2]["session"] for s in self.sent])
        self.pusher.presence("dev1", False)  # the inbox: no chat on screen shows it
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(2, len(self.sent))

    def test_client_filters_at_delivery_even_if_last_report_is_same_chat(self):
        self.devices.set_push_token("dev1", TOKEN, "sandbox", ACCOUNT, client_filters=True)
        self.pusher.presence("dev1", False, visible=("frostbyte", "session-1"))
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(1, len(self.sent))

    def test_transient_responses_retry_one_event_without_replacing_other_events(self):
        original = self.pusher.send
        answers = iter([(0, "transport"), (429, "TooManyRequests"), (503, "Shutdown"), (200, "")])
        self.pusher.send = lambda *a: (original(*a), next(answers))[1]
        self.pusher.notify(FakeTurn(), "run.completed", {})
        for calls, delay in enumerate((1, 2, 4), 1):
            self.assertEqual(calls, len(self.sent))
            self.pusher.resume_pending()  # no worker blocks or retries before the stored due time
            self.assertEqual(calls, len(self.sent))
            self.clock[0] += delay
            self.pusher.resume_pending()
        self.assertEqual(4, len(self.sent))
        self.assertEqual(1, len({headers["apns-collapse-id"] for _, headers, _ in self.sent}))
        self.assertEqual("delivered", bridge_push.recent_decisions(self.journal)[-1]["outcome"])

    def test_planning_failure_keeps_queued_alert(self):
        from unittest.mock import patch
        import sqlite3
        with patch.object(self.devices, "push_targets", side_effect=sqlite3.OperationalError("locked")):
            self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual([], self.sent)
        self.clock[0] += 1
        self.pusher.resume_pending()
        self.assertEqual(1, len(self.sent))
        self.assertEqual([], self.devices.pending_pushes(self.clock[0]))

    def test_exception_sending_to_one_phone_keeps_only_that_target(self):
        self.add_ipad()
        send = self.pusher.send
        def first(url, *args):
            if url.endswith(TOKEN):
                raise OSError("transport")
            return send(url, *args)
        self.pusher.send = first
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.pusher.send = send
        self.clock[0] += 1
        self.pusher.resume_pending()
        self.assertEqual(["cd" * 32, TOKEN], [url.rsplit("/", 1)[1] for url, _, _ in self.sent])

    def test_restart_retries_only_the_phone_that_did_not_get_the_alert(self):
        self.add_ipad()
        send = self.pusher.send
        self.pusher.send = lambda url, *args: (send(url, *args), (503, "Shutdown"))[1] if url.endswith(TOKEN) else send(url, *args)
        self.pusher.notify(FakeTurn(), "run.completed", {})
        before = len(self.sent)
        collapse = self.sent[0][1]["apns-collapse-id"]
        self.clock[0] += 61
        restarted = bridge_push.Pusher(bridge_devices.Devices(Path(self.dir.name)), config=lambda: self.config,
                                       send=send, sign=self.pusher.sign, clock=self.pusher.clock, inline=True)
        restarted.resume_pending()
        restarted.resume_pending()
        self.assertEqual(1, len(self.sent) - before)
        self.assertTrue(self.sent[-1][0].endswith(TOKEN))
        self.assertEqual(collapse, self.sent[-1][1]["apns-collapse-id"])

    def test_a_late_410_does_not_erase_a_refreshed_registration(self):
        old = self.devices.push_targets()[0]
        self.devices.set_push_token("dev1", TOKEN, "sandbox", ACCOUNT)
        self.assertFalse(self.devices.drop_push_token(TOKEN, old["updated"]))
        self.assertTrue(self.devices.has_push_token("dev1"))

    def test_foreground_report_expires(self):
        # A killed or suspended app that never said it left can hold notifications back for seconds, not forever.
        self.pusher.presence("dev1", False, visible=("frostbyte", "session-1"))
        self.assertLessEqual(bridge_push.FOREGROUND_TTL, 10)
        self.clock[0] += bridge_push.FOREGROUND_TTL - 1
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual([], self.sent)
        self.clock[0] += 2
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(1, len(self.sent))
        self.assertEqual((False, None), self.pusher.here("dev1"))

    def test_leaving_pushes_at_once_whatever_following_says(self):
        self.pusher.presence("dev1", False, visible=("frostbyte", "session-1"))
        self.pusher.presence("dev1", True, following=True)  # older apps: away but "still following"
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(1, len(self.sent))  # no 35 s grace window that silently ate the push
        self.pusher.presence("dev1", True, following=False)
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(2, len(self.sent))

    def test_a_clock_jump_back_does_not_pin_the_app_on_screen(self):
        self.pusher.presence("dev1", False, visible=("frostbyte", "session-1"))
        self.clock[0] -= 3600
        self.assertEqual((False, None), self.pusher.here("dev1"))

    def test_lineage_compares_the_chat_not_the_segment(self):
        # The phone may show a compressed chat by its newest segment while the reply names an older one.
        roots = {"tip": "root", "session-1": "root"}
        self.pusher.resolve = lambda p, s: roots.get(s, s)
        self.pusher.presence("dev1", False, visible=("frostbyte", "tip"))
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual([], self.sent)

    def test_every_device_is_told_and_decided_on_its_own(self):
        self.add_ipad()
        self.pusher.presence("dev2", False, visible=("frostbyte", "session-1"))  # reading it on the iPad
        turn = FakeTurn("dev1")
        self.pusher.notify(turn, "run.completed", {})
        self.assertEqual(["https://api.sandbox.push.apple.com/3/device/" + TOKEN], [s[0] for s in self.sent])
        self.sent.clear()
        self.pusher.presence("dev2", True)
        self.pusher.notify(FakeTurn("dev2"), "run.completed", {})  # sent from the iPad: the phone hears too
        self.assertEqual(2, len(self.sent))

    def test_categories_turned_off_are_suppressed_per_device(self):
        self.add_ipad()
        self.devices.set_push_prefs("dev1", {"replies": False})
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(["https://api.push.apple.com/3/device/" + "cd" * 32], [s[0] for s in self.sent])
        self.sent.clear()
        self.pusher.notify(FakeTurn(), "approval.request", {"request_id": "p1", "description": "rm -rf build"})
        self.assertEqual(2, len(self.sent))
        self.assertEqual("time-sensitive", self.sent[0][2]["aps"]["interruption-level"])
        self.assertEqual(("Frost needs your approval", "rm -rf build"),
                         (self.sent[0][2]["aps"]["alert"]["subtitle"], self.sent[0][2]["aps"]["alert"]["body"]))
        self.assertTrue(any("replies are off" in line for line in self.logs))

    def test_badge_counts_unread_chats_and_clears_when_read(self):
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.pusher.notify(FakeTurn(), "run.failed", {})  # same chat: still one unread chat
        other = FakeTurn()
        other.sid = "session-2"
        self.pusher.notify(other, "run.completed", {})
        self.assertEqual([1, 1, 2], [s[2]["aps"]["badge"] for s in self.sent])
        self.assertEqual(1, self.pusher.read("frostbyte", "session-1"))
        self.assertEqual(0, self.pusher.read("frostbyte", "session-2"))
        self.assertEqual(0, self.pusher.badge())

    def test_a_chat_on_screen_does_not_become_unread(self):
        self.pusher.presence("dev1", False, visible=("frostbyte", "session-1"))
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(0, self.pusher.badge())

    def test_one_outcome_per_turn_and_approvals_per_prompt(self):
        turn = FakeTurn()
        self.pusher.notify(turn, "run.completed", {})
        self.pusher.notify(turn, "run.failed", {})
        self.assertEqual(1, len(self.sent))
        asks = FakeTurn()
        self.pusher.notify(asks, "approval.request", {"request_id": "p1"})
        self.pusher.notify(asks, "approval.request", {"request_id": "p1"})
        self.pusher.notify(asks, "approval.request", {"request_id": "p2"})
        self.assertEqual(3, len(self.sent))
        self.assertEqual("Open the chat to review the request.", self.sent[1][2]["aps"]["alert"]["body"])
        self.assertNotEqual(self.sent[1][1]["apns-collapse-id"], self.sent[2][1]["apns-collapse-id"])

    def test_question_pushes_once_per_prompt(self):
        # Hermes asking a question waits on the person exactly like an approval does.
        turn = FakeTurn()
        self.pusher.notify(turn, "clarify.request", {"request_id": "q1", "question": "Which branch?"})
        self.pusher.notify(turn, "clarify.request", {"request_id": "q1"})
        self.pusher.notify(turn, "approval.request", {"request_id": "q1"})  # a different prompt kind, same id
        self.assertEqual(["Frost has a question", "Frost needs your approval"],
                         [s[2]["aps"]["alert"]["subtitle"] for s in self.sent])
        self.assertEqual("Which branch?", self.sent[0][2]["aps"]["alert"]["body"])
        self.pusher.notify(turn, "run.completed", {})
        self.assertEqual(3, len(self.sent))  # prompts never use up the turn's outcome push

    def test_claims_cover_the_turn_and_a_little_after(self):
        turn = FakeTurn()
        turn.started = 900.0
        turn.canonical_sid = "live-1"
        self.pusher.notify(turn, "run.completed", {})
        self.assertTrue(self.pusher.claimed("frostbyte", "frostbyte/session-1", 950.0))
        self.assertTrue(self.pusher.claimed("frostbyte", "frostbyte/live-1", 1003.0))
        self.assertFalse(self.pusher.claimed("frostbyte", "frostbyte/session-1", 1010.0))  # a later turn
        self.assertFalse(self.pusher.claimed("frostbyte", "frostbyte/session-1", 800.0))  # an earlier one
        self.assertFalse(self.pusher.claimed("other", "frostbyte/session-1", 950.0))
        self.pusher.live_turns = lambda: [("frostbyte", ("running",), 990.0, None),
                                          ("frostbyte", ("stopped",), 990.0, 1000.0)]
        self.assertTrue(self.pusher.claimed("frostbyte", "frostbyte/running", 5000.0))
        self.assertTrue(self.pusher.claimed("frostbyte", "frostbyte/stopped", 1004.0))  # cancelled: no push at all
        self.assertFalse(self.pusher.claimed("frostbyte", "frostbyte/stopped", 1100.0))
        self.pusher.live_turns = lambda: 1 / 0
        self.assertFalse(self.pusher.claimed("frostbyte", "frostbyte/x", 950.0))  # never raises

    def test_every_decision_is_journaled_without_secrets(self):
        self.add_ipad()
        self.pusher.presence("dev2", False, visible=("frostbyte", "session-1"))
        self.pusher.notify(FakeTurn(), "run.completed", {"output": "private words"})
        entries = bridge_push.recent_decisions(self.journal)
        self.assertEqual({("delivered", "dev1"), ("suppressed", "dev2")}, {(e["outcome"], e["device"]) for e in entries})
        self.assertEqual("the chat is on screen", next(e["reason"] for e in entries if e["outcome"] == "suppressed"))
        raw = self.journal.read_text()
        for secret in (TOKEN, "cd" * 32, "bearer", "private words"):
            self.assertNotIn(secret, raw)
        self.assertEqual(0o600, self.journal.stat().st_mode & 0o777)
        self.assertTrue(any("suppressed, the chat is on screen" in line for line in self.logs))
        self.assertTrue(any("delivered, sandbox" in line for line in self.logs))

    def test_no_phone_is_journaled_too(self):
        self.devices.clear_push_token("dev1")
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(["skipped"], [e["outcome"] for e in bridge_push.recent_decisions(self.journal)])

    def test_journal_stays_small(self):
        self.pusher.JOURNAL_BYTES = 4000
        for n in range(80):
            self.pusher.announce(alert(key="k%d" % n))
        self.assertLess(self.journal.stat().st_size, 4000 + 400)
        self.assertTrue(bridge_push.recent_decisions(self.journal, 5))  # the newest survive, still readable

    def test_unconfigured_is_silent(self):
        self.config = None
        turn = FakeTurn()
        self.pusher.notify(turn, "run.completed", {})
        self.assertEqual(([], True), (self.sent, turn.notified))
        self.assertEqual("available", bridge_push.recent_decisions(self.journal)[-1]["outcome"])
        self.assertEqual(["reply"], [alert["kind"] for alert in self.pusher.local_events("dev1", 0)[1]])

    def test_local_feed_replays_each_devices_quiet_choice_and_unread_state(self):
        self.config = None
        self.add_ipad()
        self.devices.set_push_prefs("dev2", {"tasks": False})
        self.pusher.announce_soon(self.trailing())
        self.clock[0] += 1
        self.pusher.announce_soon(self.trailing(key="bg:2"))
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(1, self.pusher.badge())
        for _ in range(2):  # a repeated cursor replays the same decisions
            _, phone = self.pusher.local_events("dev1", 0)
            self.assertEqual([False, True, False], [event["quiet"] for event in phone])
            self.assertTrue(all("local_targets" not in event for event in phone))
            _, ipad = self.pusher.local_events("dev2", 0)
            self.assertEqual([("reply", False)], [(event["kind"], event["quiet"]) for event in ipad])
        self.assertEqual(6, len(bridge_push.recent_decisions(self.journal)))
        self.pusher.read("frostbyte", "session-1")
        self.pusher.announce_soon(self.trailing(key="bg:2"))
        self.assertEqual(0, self.pusher.badge())  # duplicate enqueue cannot undo a read

    def test_jwt_is_cached_then_refreshed(self):
        for _ in range(3):
            self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(1, len(self.signs))
        self.clock[0] += bridge_push.JWT_LIFETIME + 1
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(2, len(self.signs))

    def test_410_and_bad_token_are_dropped(self):
        for answer in ((410, "Unregistered"), (400, "BadDeviceToken")):
            self.devices.set_push_token("dev1", TOKEN, "sandbox", ACCOUNT)
            self.answer = answer
            self.pusher.notify(FakeTurn(), "run.completed", {})
            self.assertEqual([], self.devices.push_targets(), answer)
        self.assertEqual("dropped", bridge_push.recent_decisions(self.journal)[-1]["outcome"])
        self.devices.set_push_token("dev1", TOKEN, "sandbox", ACCOUNT)
        self.answer = (500, "InternalServerError")
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(1, len(self.devices.push_targets()))  # transient errors keep the token
        last = bridge_push.recent_decisions(self.journal)[-1]
        self.assertEqual(("failed", "APNs 500 InternalServerError"), (last["outcome"], last["reason"]))

    def test_a_new_token_replaces_the_old_one_for_the_device(self):
        # One current token per device: a reinstall's new token takes the place of the dead one.
        self.devices.set_push_token("dev1", "ee" * 32, "production", ACCOUNT)
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(["https://api.push.apple.com/3/device/" + "ee" * 32], [s[0] for s in self.sent])

    def test_logs_never_hold_secrets(self):
        self.answer = (410, "Unregistered")
        self.pusher.notify(FakeTurn(), "run.completed", {"output": "private words"})
        self.assertTrue(self.logs)
        self.assertFalse(any(TOKEN in line or "bearer" in line.lower() or "private" in line for line in self.logs))

    def test_expired_provider_token_is_replaced_but_not_within_20_minutes(self):
        # APNs answers TooManyProviderTokenUpdates to a new token sooner than 20 minutes after the last one, so a
        # rejected token is reused until then (one bad answer must not mint a token per phone per second).
        self.answer = (403, "ExpiredProviderToken")
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(1, len(self.signs))
        self.clock[0] += bridge_push.JWT_MIN_INTERVAL + 1
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(2, len(self.signs))
        self.answer = (200, "")
        self.clock[0] += 60
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(2, len(self.signs))  # the new token is good: kept for its whole lifetime

    def test_clock_going_backwards_mints_a_new_token(self):
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.clock[0] -= 7200
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(2, len(self.signs))

    def test_phone_reported_topic_wins_over_the_setting(self):
        self.devices.set_push_token("dev1", TOKEN, "sandbox", ACCOUNT, "com.phone.reported")
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual("com.phone.reported", self.sent[-1][1]["apns-topic"])
        self.devices.set_push_token("dev1", TOKEN, "sandbox", ACCOUNT)  # an older build
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual("com.example.app", self.sent[-1][1]["apns-topic"])

    def test_topic_errors_keep_the_token(self):
        # A wrong HERMES_MOBILE_APNS_TOPIC is configuration, not a dead phone: dropping erased every token.
        for reason in ("DeviceTokenNotForTopic", "TopicDisallowed"):
            self.answer = (400, reason)
            self.pusher.notify(FakeTurn(), "run.completed", {})
            self.assertEqual([TOKEN], [r["token"] for r in self.devices.push_targets()], reason)
        self.assertTrue(any("topic" in line for line in self.logs))

    def test_bad_device_token_tries_the_other_environment_once(self):
        answers = {"sandbox": (400, "BadDeviceToken"), "production": (200, "")}

        def send(url, headers, body):
            self.sent.append((url, headers, json.loads(body)))
            return answers["sandbox" if "sandbox" in url else "production"]

        self.pusher.send = send
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(["https://api.sandbox.push.apple.com/3/device/" + TOKEN,
                          "https://api.push.apple.com/3/device/" + TOKEN], [s[0] for s in self.sent])
        self.assertEqual("production", self.devices.push_targets()[0]["env"])  # remembered
        self.sent.clear()
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(1, len(self.sent))
        answers["production"] = (400, "BadDeviceToken")
        answers["sandbox"] = (400, "BadDeviceToken")
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual([], self.devices.push_targets())  # refused in both: really dead

    def test_wrong_topic_in_other_environment_preserves_registration(self):
        answers = iter([(400, "BadDeviceToken"), (400, "DeviceTokenNotForTopic")])
        self.pusher.send = lambda *args: next(answers)
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual([TOKEN], [row["token"] for row in self.devices.push_targets()])
        self.assertIn("DeviceTokenNotForTopic", bridge_push.recent_decisions(self.journal)[-1]["reason"])

    def test_unicode_alert_fits_apns_payload_budget(self):
        wire = []
        self.pusher.send = lambda url, headers, body: wire.append(body.encode()) or (200, "")
        self.pusher.chat_title = lambda *_: "🌍" * 80
        self.pusher.title = lambda *_: "🌍" * 80
        self.pusher.notify(FakeTurn(), "run.completed", {"output": "Ok" + "🌍" * 176})
        self.assertLessEqual(len(wire[0]), 4096)
        self.assertEqual("Ok" + "🌍" * 176, json.loads(wire[0])["aps"]["alert"]["body"])

    def test_unreadable_bot_list_and_title_still_notify(self):
        def broken(*args):
            raise OSError("config.yaml")

        self.pusher.title = broken
        self.pusher.chat_title = broken
        self.pusher.resolve = broken
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.assertEqual(("frostbyte", "frostbyte"), (self.sent[0][2]["aps"]["alert"]["title"],
                                                      self.sent[0][2]["aps"]["alert"]["subtitle"]))

    def test_status_file_keeps_the_last_answers_without_secrets(self):
        status = Path(self.dir.name) / "push" / "status.json"
        self.pusher.status = status
        self.pusher.notify(FakeTurn(), "run.completed", {})
        self.answer = (403, "InvalidProviderToken")
        self.pusher.notify(FakeTurn(), "run.failed", {})
        self.answer = (200, "")
        self.clock[0] += 5
        self.pusher.notify(FakeTurn(), "run.completed", {})
        state = bridge_push.last_result(status)
        self.assertEqual((200, "reply", "sandbox"), (state["last"]["status"], state["last"]["event"], state["last"]["env"]))
        self.assertEqual((403, "InvalidProviderToken"), (state["last_error"]["status"], state["last_error"]["reason"]))
        raw = status.read_text()
        self.assertNotIn(TOKEN, raw)
        self.assertNotIn("bearer", raw.lower())
        self.assertEqual(0o600, status.stat().st_mode & 0o777)

    def test_test_push_reaches_every_phone_and_opens_no_chat(self):
        self.add_ipad()
        results = self.pusher.test()
        self.assertEqual([200, 200], [r[1] for r in results])
        self.assertEqual({bridge_push.TEST_COLLAPSE_ID}, {s[1]["apns-collapse-id"] for s in self.sent})
        self.assertEqual([{"aps"}, {"aps"}], [set(s[2]) for s in self.sent])

    def test_viewing_a_chat_in_presence_marks_it_read(self):
        self.pusher.notify(FakeTurn(), "run.completed", {"output": "Done."})
        self.assertEqual(1, self.pusher.badge())
        self.pusher.presence("dev1", False, visible=("frostbyte", "session-1"))
        self.assertEqual(0, self.pusher.badge())

    def test_active_reader_on_one_device_does_not_mark_chat_unread_for_badge(self):
        self.add_ipad()
        self.pusher.presence("dev1", False, visible=("frostbyte", "session-1"))  # iPhone is reading it; iPad is away
        self.pusher.notify(FakeTurn(), "run.completed", {"output": "Reply."})
        self.assertEqual(1, len(self.sent))  # iPad was notified
        self.assertEqual(0, self.pusher.badge())  # but the chat is not stuck unread because iPhone is reading it
        self.assertEqual(0, self.sent[0][2]["aps"]["badge"])


class Config(unittest.TestCase):
    def test_env(self):
        with tempfile.NamedTemporaryFile() as key:
            env = {"HERMES_MOBILE_APNS_KEY_PATH": key.name, "HERMES_MOBILE_APNS_KEY_ID": "K", "HERMES_MOBILE_APNS_TEAM_ID": "T"}
            config = bridge_push.Config.from_env(env)
            self.assertEqual(("K", "T", bridge_push.DEFAULT_TOPIC), (config.key_id, config.team_id, config.topic))
            env["HERMES_MOBILE_APNS_TOPIC"] = "com.me.app"
            self.assertEqual("com.me.app", bridge_push.Config.from_env(env).topic)
            del env["HERMES_MOBILE_APNS_TEAM_ID"]
            self.assertIsInstance(bridge_push.Config.from_env(env), bridge_push.relay.RelayConfig)
        self.assertIsInstance(bridge_push.Config.from_env({}), bridge_push.relay.RelayConfig)
        self.assertIsNone(bridge_push.Config.from_env({"HERMES_MOBILE_PUSH_RELAY":"off", "HERMES_MOBILE_APNS_KEY_PATH": "/nope", "HERMES_MOBILE_APNS_KEY_ID": "K",
                                                        "HERMES_MOBILE_APNS_TEAM_ID": "T"}))

    def test_host_override_is_for_a_local_mock_only(self):
        with tempfile.NamedTemporaryFile() as key:
            env = {"HERMES_MOBILE_APNS_KEY_PATH": key.name, "HERMES_MOBILE_APNS_KEY_ID": "K", "HERMES_MOBILE_APNS_TEAM_ID": "T"}
            self.assertEqual("https://api.sandbox.push.apple.com/3/device/" + TOKEN,
                             bridge_push.Config.from_env(env).url("sandbox", TOKEN))
            env["HERMES_MOBILE_APNS_HOST"] = "https://localhost:8443/"
            config = bridge_push.Config.from_env(env)
            self.assertEqual(["https://localhost:8443/3/device/" + TOKEN] * 2,
                             [config.url(e, TOKEN) for e in ("sandbox", "production")])
            env["HERMES_MOBILE_APNS_HOST"] = "http://plain.example"  # never cleartext
            self.assertEqual("https://api.push.apple.com/3/device/" + TOKEN,
                             bridge_push.Config.from_env(env).url("production", TOKEN))


@unittest.skipUnless(Path("/usr/bin/curl").exists(), "curl needed")
class CurlSender(unittest.TestCase):
    def test_request_reaches_server_with_headers_and_body_and_reason_is_parsed(self):
        from http.server import BaseHTTPRequestHandler, HTTPServer
        seen = {}

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                seen["path"], seen["headers"] = self.path, dict(self.headers)
                seen["body"] = self.rfile.read(int(self.headers["Content-Length"]))
                self.send_response(410)
                self.end_headers()
                self.wfile.write(b'{"reason":"Unregistered"}')

            def log_message(self, *args):
                pass

        server = HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        body = json.dumps({"aps": {"alert": {"title": 'Q"uote \\ back'}}}, ensure_ascii=True)
        status, reason = bridge_push.curl_send("http://127.0.0.1:%d/3/device/%s" % (server.server_port, TOKEN),
                                               {"authorization": "bearer SECRET", "apns-topic": "com.x"}, body)
        self.assertEqual((410, "Unregistered"), (status, reason))
        self.assertEqual("/3/device/" + TOKEN, seen["path"])
        self.assertEqual("bearer SECRET", seen["headers"]["authorization"])
        self.assertEqual(body, seen["body"].decode())

    def test_unreachable_is_a_transport_failure(self):
        self.assertEqual((0, "transport"), bridge_push.curl_send("http://127.0.0.1:1/x", {}, "{}", timeout=3))


@unittest.skipUnless(bridge_turns, "bridge_turns needs Hermes's venv")
class TurnHook(unittest.TestCase):
    def test_hook_runs_for_outcomes_only_and_cannot_break_a_turn(self):
        seen = []
        old = bridge_turns.EVENT_HOOK
        bridge_turns.EVENT_HOOK = lambda turn, name, fields: seen.append(name)
        self.addCleanup(setattr, bridge_turns, "EVENT_HOOK", old)
        turn = bridge_turns.Turn("p", Path("."), "s", "hi", {})
        turn.push("message.delta", delta="x")
        turn.push("approval.request", request_id="r")
        turn.push("clarify.request", request_id="q", question="Which branch?")
        turn.push("steer.picked_up", submission_id="x")
        turn.push("run.completed", output="done")
        bridge_turns._HOOKS.submit(lambda: None).result(5)  # hooks run in order on their own thread
        self.assertEqual(["approval.request", "clarify.request", "run.completed"], seen)
        self.assertEqual(set(bridge_push.TURN_EVENTS), set(bridge_turns.PUSH_EVENTS))
        bridge_turns.EVENT_HOOK = lambda *a: 1 / 0
        turn.push("run.failed", error="x")  # must not raise
        bridge_turns._HOOKS.submit(lambda: None).result(5)

    def test_a_stalled_hook_cannot_hold_a_turn_open_or_freeze_the_turn_loop(self):
        # Build 91 phone, build 89 bridge: the push hook blocked on the turn loop right after run.completed. The
        # turn never finished, every stop/queue/steer on the loop timed out, and the phone kept re-following a turn
        # whose own checkpoint said it had completed (several times a second, for hours).
        release, entered = threading.Event(), threading.Event()

        def stalled(turn, name, fields):
            entered.set()
            release.wait(30)

        old = bridge_turns.EVENT_HOOK
        bridge_turns.EVENT_HOOK = stalled
        self.addCleanup(setattr, bridge_turns, "EVENT_HOOK", old)
        self.addCleanup(release.set)
        turn = bridge_turns.Turn("p", Path("."), "s-stall", "hi", {})

        async def complete():
            bridge_turns._settle(turn, {"outcome": "completed", "text": "done"})
            turn.finish()

        bridge_turns.run(complete(), timeout=3)
        self.assertTrue(entered.wait(3), "the hook still runs")
        self.assertTrue(turn.done, "the turn ends while its notification is still being prepared")
        self.assertEqual("run.completed", turn.summary()["done"] and turn._terminal["event"])
        # The loop every chat shares still answers while the hook is stuck.
        self.assertIsNone(bridge_turns.run(asyncio.sleep(0), timeout=2))
        release.set()
        bridge_turns._HOOKS.submit(lambda: None).result(5)

    def test_sender_is_known_before_the_turn_runs(self):
        # The phone-turn marker names the sending phone, so the sender must be known before the turn can run.
        from unittest.mock import patch
        seen = []

        def scheduled(coro, loop):
            seen.extend(t.device_id for t in bridge_turns.TURNS.values() if t.sid == "s-sender")
            coro.close()

        with patch.dict(bridge_turns.TURNS, clear=True), \
                patch.object(bridge_turns.asyncio, "run_coroutine_threadsafe", side_effect=scheduled):
            bridge_turns.start_turn("p", Path("."), "s-sender", "hi", {}, device_id="dev9")
        self.assertEqual(["dev9"], seen)

    def test_attach_counts_per_device(self):
        turn = bridge_turns.Turn("p", Path("."), "s", "hi", {})
        turn.attach("a"); turn.attach("a"); turn.detach("a")
        self.assertEqual(1, turn.watchers["a"])
        turn.detach("a"); turn.detach("a")
        self.assertEqual(0, turn.watchers["a"])


try:
    import test_device_grants as grants
except Exception:  # pragma: no cover
    grants = None


@unittest.skipUnless(grants and bridge_turns, "needs the bridge HTTP harness and Hermes's venv")
class PushRoutes(unittest.TestCase):
    # Borrow the device-grant fixture without inheriting (and re-running) its tests.
    setUp = grants.DeviceGrantTests.setUp if grants else None
    serve = grants.DeviceGrantTests.serve if grants else None
    request = grants.DeviceGrantTests.request if grants else None
    pair = grants.DeviceGrantTests.pair if grants else None

    def test_relay_registration_is_bound_to_token_and_gated_by_capability(self):
        from unittest.mock import patch
        from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
        public = X25519PrivateKey.generate().public_key().public_bytes_raw()
        phone = self.pair()
        grant = {"id": hashlib.sha256(("sandbox/" + TOKEN).encode()).hexdigest(),
                 "send": "a" * 72, "publicKey": base64.b64encode(public).decode()}
        body = {"token": TOKEN, "environment": "sandbox", "account": ACCOUNT, "topic": "wtf.zayd.hermesmobile"}
        with patch.object(bridge_push.Config, "from_env", return_value=bridge_push.relay.RelayConfig("https://relay.example")):
            self.assertIn("push_relay_v1", self.request("GET", "/m/capabilities", phone)[1]["features"])
            self.assertFalse(self.request("POST", "/m/push/token", phone, body)[1]["enabled"])
            self.assertEqual(400, self.request("POST", "/m/push/token", phone, {**body, "relay": {**grant, "id": TOKEN}})[0])
            self.assertTrue(self.request("POST", "/m/push/token", phone, {**body, "relay": grant})[1]["enabled"])
            _, presence = self.request("POST", "/m/push/presence", phone, {"away": True, "local_after": -1})
            self.assertTrue(presence["push_enabled"])
        self.assertIsNone(bridge_push.Config.from_env({"HERMES_MOBILE_PUSH_RELAY": "off"}))

    def test_register_presence_and_revocation_over_http(self):
        phone = self.pair()
        body = {"token": TOKEN, "environment": "sandbox", "account": ACCOUNT}
        self.assertEqual(401, self.request("POST", "/m/push/token", None, body)[0])  # grant auth required
        self.assertEqual(200, self.request("POST", "/m/push/token", phone, body)[0])
        for bad in ({**body, "token": "nothex"}, {**body, "environment": "dev"}, {**body, "environment": []},
                    {**body, "account": ""}, {},
                    {**body, "topic": "not a bundle id"}, {**body, "topic": 7}):
            self.assertEqual(400, self.request("POST", "/m/push/token", phone, bad)[0], bad)
        self.assertEqual(200, self.request("POST", "/m/push/presence", phone, {"away": True})[0])
        self.assertEqual(400, self.request("POST", "/m/push/presence", phone, {"away": "yes"})[0])
        self.assertEqual(200, self.request("POST", "/m/push/presence", phone, {"away": True, "following": False})[0])
        self.assertEqual(400, self.request("POST", "/m/push/presence", phone, {"away": True, "following": "no"})[0])
        features = self.request("GET", "/m/capabilities", phone)[1]["features"]
        self.assertIn("push_v1", features)
        self.assertIn("push_v2", features)
        # The chat on screen, the badge, and read state.
        here = {"away": False, "visible": {"profile": "default", "session": "s1"}}
        status, answer = self.request("POST", "/m/push/presence", phone, here)
        self.assertEqual((200, 0, bridge_push.FOREGROUND_TTL), (status, answer["badge"], answer["ttl"]))
        for bad in ({"away": False, "visible": {"profile": "../x", "session": "s1"}},
                    {"away": False, "visible": {"profile": "default"}}, {"away": False, "visible": "s1"}):
            self.assertEqual(400, self.request("POST", "/m/push/presence", phone, bad)[0], bad)
        self.b.devices().mark_unread("default/s1")
        self.assertEqual(1, self.request("POST", "/m/push/presence", phone, {"away": True})[1]["badge"])
        self.assertEqual(0, self.request("POST", "/m/push/read", phone, {"profile": "default", "session": "s1"})[1]["badge"])
        self.assertEqual(400, self.request("POST", "/m/push/read", phone, {"profile": "default"})[0])
        # Per-category choices, each on by default.
        self.assertEqual({c: True for c in bridge_push.CATEGORIES}, self.request("GET", "/m/push/prefs", phone)[1])
        status, prefs = self.request("POST", "/m/push/prefs", phone, {"replies": False})
        self.assertEqual((200, False, True), (status, prefs["replies"], prefs["approvals"]))
        self.assertFalse(self.request("GET", "/m/push/prefs", phone)[1]["replies"])
        for bad in ({}, {"replies": "no"}, {"everything": False}):
            self.assertEqual(400, self.request("POST", "/m/push/prefs", phone, bad)[0], bad)
        self.assertEqual([TOKEN], [r["token"] for r in self.b.devices().push_targets()])
        self.assertEqual(200, self.request("POST", "/m/push/token", phone, {**body, "topic": "com.phone.app"})[0])
        self.assertEqual(["com.phone.app"], [r["topic"] for r in self.b.devices().push_targets()])
        self.assertEqual(200, self.request("DELETE", "/m/push/token", phone)[0])
        self.assertEqual([], self.b.devices().push_targets())
        self.request("POST", "/m/push/token", phone, body)
        self.assertEqual(200, self.request("DELETE", "/m/devices/current", phone)[0])
        self.assertEqual([], self.b.devices().push_targets())

    def test_local_presence_feed_delivers_distinct_prompt_kinds_once(self):
        phone = self.pair()
        push = self.b.pusher()
        turn = FakeTurn()
        request = lambda after: self.request("POST", "/m/push/presence", phone,
                                             {"away": True, "local_after": after})[1]
        start = request(-1)["local_cursor"]
        push.notify(turn, "approval.request", {"request_id": "x"})
        push.notify(turn, "clarify.request", {"request_id": "y"})
        push.notify(turn, "clarify.request", {"request_id": "y"})
        push.notify(turn, "run.completed", {})
        reply = request(start)
        self.assertEqual(["approval", "question", "reply"], [event["kind"] for event in reply["local_events"]])
        self.assertEqual([], request(reply["local_cursor"])["local_events"])
        self.assertFalse(reply["push_enabled"])

    def test_bridge_turns_are_claimed_running_and_after(self):
        from unittest.mock import patch
        live = bridge_turns.Turn("default", Path("."), "s-live", "hi", {})
        done = bridge_turns.Turn("default", Path("."), "s-done", "hi", {})
        done.finish()
        with patch.dict(bridge_turns.TURNS, {live.id: live, done.id: done}, clear=True):
            spans = {t[1][0]: t for t in self.b._live_turns()}
        self.assertIsNone(spans["s-live"][3])
        self.assertEqual(done.ended, spans["s-done"][3])
        self.assertEqual(("default", ("s-live", "s-live")), spans["s-live"][:2])


if __name__ == "__main__":
    unittest.main()
