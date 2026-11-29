"""Mirrored composer drafts: /m/drafts over real HTTP, plus the store's expiry and file safety."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import http.client
import json
import os
import stat
import sys
import tempfile
import threading
import time
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch
from urllib.parse import quote

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_drafts
import hermes_mobile_bridge as bridge

PHONE_A = "a" * 32
PHONE_B = "b" * 32
SCOPE = "default|session/20261129_abc"


class HTTPDrafts(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="drafts-"))).resolve()
        self.state = self.tmp / "mobile"
        self.state.mkdir(mode=0o700)
        self.enterContext(patch.object(bridge, "STATE_DIR", self.state))
        bridge._DRAFTS.clear()
        self.addCleanup(bridge._DRAFTS.clear)
        self.token = bridge.make_token("phone one")
        self.other = bridge.make_token("phone two")
        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), bridge.H)
        self.srv.daemon_threads = True
        threading.Thread(target=self.srv.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.addCleanup(self.srv.server_close)
        self.addCleanup(self.srv.shutdown)

    def req(self, method, path, body=None, token=None, install=PHONE_A, raw=None):
        c = http.client.HTTPConnection("127.0.0.1", self.srv.server_address[1], timeout=10)
        h = {}
        if token is not False:
            h["Authorization"] = "Bearer " + (token or self.token)
        if install:
            h["X-HM-Install"] = install
        data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
        c.request(method, path, body=data, headers=h)
        r = c.getresponse()
        out = r.read()
        c.close()
        return r.status, (json.loads(out) if out else None)

    def put(self, text, scope=SCOPE, **kw):
        body = {"scope": scope, "text": text, **{k: v for k, v in kw.items() if k in ("pastes", "attachments", "edited")}}
        return self.req("PUT", "/m/drafts", body, **{k: v for k, v in kw.items() if k in ("token", "install")})

    def get(self, scope=SCOPE, **kw):
        return self.req("GET", "/m/drafts?scope=" + quote(scope, safe=""), **kw)

    def test_requires_a_signed_in_device(self):
        for method in ("GET", "PUT", "DELETE"):
            code, _ = self.req(method, "/m/drafts?scope=x", {"scope": "x", "text": "hi"}, token=False)
            self.assertEqual(code, 401, method)
            code, _ = self.req(method, "/m/drafts?scope=x", {"scope": "x", "text": "hi"}, token="hm2.bogus.sig")
            self.assertEqual(code, 401, method)
        self.assertFalse(list((self.state / "drafts").glob("*/*.json")) if (self.state / "drafts").exists() else [])

    def test_round_trip_keeps_text_pastes_and_attachment_references(self):
        long = "a long unsent message " * 400
        pastes = [{"id": "8B0D1C4E-0000-0000-0000-000000000001", "text": "pasted block", "quote": True}]
        files = [{"filename": "photo.jpg", "mime": "image/jpeg", "size": 1234, "sha256": "ff" * 32,
                  "localFile": "x.jpg", "base64": "QUJD" * 100}]
        code, body = self.put(long, pastes=pastes, attachments=files, edited=1000.5)
        self.assertEqual((code, body["saved"], body["stale"]), (200, True, False))
        code, body = self.get()
        self.assertEqual(code, 200)
        draft = body["draft"]
        self.assertEqual((draft["scope"], draft["text"], draft["pastes"]), (SCOPE, long, pastes))
        self.assertEqual(draft["edited"], 1000.5)
        # References only: the phone keeps the file; its bytes never ride along.
        self.assertEqual(draft["attachments"], [{"filename": "photo.jpg", "mime": "image/jpeg", "size": 1234,
                                                 "sha256": "ff" * 32, "localFile": "x.jpg"}])
        code, listing = self.req("GET", "/m/drafts")
        self.assertEqual((code, [d["scope"] for d in listing["drafts"]]), (200, [SCOPE]))

    def test_files_are_private_and_written_whole(self):
        self.put("secret plans")
        root = self.state / "drafts"
        self.assertEqual(stat.S_IMODE(root.stat().st_mode), 0o700)
        files = list(root.glob("*/*"))
        self.assertEqual(len(files), 1)
        self.assertEqual(stat.S_IMODE(files[0].stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(files[0].parent.stat().st_mode), 0o700)
        self.assertEqual(json.loads(files[0].read_text())["text"], "secret plans")
        self.assertNotIn(SCOPE, files[0].name)

    def test_delete_and_missing(self):
        self.put("bye")
        self.assertEqual(self.req("DELETE", "/m/drafts?scope=" + quote(SCOPE, safe=""))[1], {"removed": True})
        self.assertEqual(self.get()[0], 404)
        self.assertEqual(self.req("DELETE", "/m/drafts?scope=" + quote(SCOPE, safe=""))[1], {"removed": False})

    def test_a_late_delete_keeps_a_newer_edit(self):
        self.put("typed after the send", edited=200.0)
        code, body = self.req("DELETE", "/m/drafts?scope=%s&before=150" % quote(SCOPE, safe=""))
        self.assertEqual((code, body["removed"]), (200, False))
        self.assertEqual(self.get()[1]["draft"]["text"], "typed after the send")
        self.assertTrue(self.req("DELETE", "/m/drafts?scope=%s&before=200" % quote(SCOPE, safe=""))[1]["removed"])

    def test_an_out_of_order_save_never_replaces_a_newer_one(self):
        self.put("newer", edited=20.0)
        code, body = self.put("older", edited=10.0)
        self.assertEqual((code, body["saved"], body["stale"]), (200, False, True))
        self.assertEqual(self.get()[1]["draft"]["text"], "newer")

    def test_size_cap(self):
        code, body = self.put("x" * (bridge_drafts.MAX_DRAFT_BYTES + 10))
        self.assertEqual((code, body["code"]), (413, "too_large"))
        self.assertEqual(self.get()[0], 404)
        code, _ = self.put("x" * (bridge_drafts.MAX_DRAFT_BYTES - 4096))
        self.assertEqual(code, 200)

    def test_bad_requests(self):
        self.assertEqual(self.req("PUT", "/m/drafts", {"text": "no scope"})[0], 400)
        self.assertEqual(self.req("PUT", "/m/drafts", {"scope": "a\nb", "text": "x"})[0], 400)
        self.assertEqual(self.req("PUT", "/m/drafts", {"scope": "s", "text": 5})[0], 400)
        self.assertEqual(self.req("PUT", "/m/drafts", {"scope": "s", "text": "x", "pastes": "nope"})[0], 400)
        self.assertEqual(self.req("PUT", "/m/drafts", {"scope": "s", "text": "x", "edited": "soon"})[0], 400)
        self.assertEqual(self.req("DELETE", "/m/drafts?scope=s&before=never")[0], 400)
        self.assertEqual(self.req("POST", "/m/drafts", {"scope": "s"})[0], 405)

    def test_phones_and_owners_are_isolated(self):
        self.put("phone A's draft")
        # Another phone (its own install id) sees nothing and cannot delete A's copy.
        self.assertEqual(self.get(token=self.other, install=PHONE_B)[0], 404)
        self.assertEqual(self.req("GET", "/m/drafts", token=self.other, install=PHONE_B)[1]["drafts"], [])
        self.assertFalse(self.req("DELETE", "/m/drafts?scope=" + quote(SCOPE, safe=""),
                                  token=self.other, install=PHONE_B)[1]["removed"])
        # A device that sends no install id is keyed by its own grant, so it can't see A's either.
        self.assertEqual(self.get(token=self.other, install=None)[0], 404)
        self.put("grant-only draft", token=self.other, install=None)
        self.assertEqual(self.get(install=None)[0], 404)
        self.assertEqual(self.get(token=self.other, install=None)[1]["draft"]["text"], "grant-only draft")
        # Owner-scope tokens share the owner's bucket, apart from every ordinary phone.
        with patch.dict(os.environ, {"HERMES_MOBILE_OWNER_MANAGED": "1"}):
            owner = bridge.make_token("owner phone", owner=True)
            self.assertEqual(self.get(token=owner, install=PHONE_A)[0], 404)
            self.put("owner draft", token=owner, install=PHONE_A)
            new_owner_phone = bridge.make_token("replacement phone", owner=True)
            self.assertEqual(self.get(token=new_owner_phone, install=PHONE_B)[1]["draft"]["text"], "owner draft")
        self.assertEqual(self.get()[1]["draft"]["text"], "phone A's draft")

    def test_re_pairing_the_same_phone_finds_its_draft(self):
        self.put("written before the gateway update")
        # A new grant (new token, new device id) from the same phone install.
        fresh = bridge.make_token("phone one")
        self.assertEqual(self.get(token=fresh)[1]["draft"]["text"], "written before the gateway update")

    def test_capabilities_name_the_bridge_and_the_feature(self):
        code, caps = self.req("GET", "/m/capabilities")
        self.assertEqual(code, 200)
        self.assertIn("drafts_v1", caps["features"])
        self.assertRegex(caps["bridge_id"], r"^[0-9a-f]{32}$")
        # Stable across requests and sign-ins, so the phone can key drafts by it.
        self.assertEqual(self.req("GET", "/m/capabilities", token=self.other)[1]["bridge_id"], caps["bridge_id"])
        self.assertEqual(stat.S_IMODE((self.state / "bridge_id").stat().st_mode), 0o600)


class Expiry(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="drafts-exp-")))
        self.now = time.time()
        self.store = bridge_drafts.Drafts(self.tmp, clock=lambda: self.now)

    def test_drafts_live_for_months_not_a_day(self):
        self.store.put("install:" + PHONE_A, {"scope": SCOPE, "text": "slow thought"})
        for days in (1, 2, 7, 30, 89):
            self.now = time.time() + days * 86400
            self.assertIsNotNone(self.store.get("install:" + PHONE_A, SCOPE), days)
            self.assertEqual(self.store.prune(force=True), 0, days)
        self.now = time.time() + (bridge_drafts.EXPIRE_DAYS + 1) * 86400
        self.assertEqual(self.store.prune(force=True), 1)
        self.assertIsNone(self.store.get("install:" + PHONE_A, SCOPE))
        self.assertGreaterEqual(bridge_drafts.EXPIRE_DAYS, 90)

    def test_touching_a_draft_restarts_its_clock(self):
        self.store.put("install:" + PHONE_A, {"scope": SCOPE, "text": "v1"})
        self.now += 80 * 86400
        self.store.put("install:" + PHONE_A, {"scope": SCOPE, "text": "v2"})
        os.utime(next(self.tmp.glob("drafts/*/*.json")), (self.now, self.now))
        self.now += 80 * 86400
        self.assertEqual(self.store.get("install:" + PHONE_A, SCOPE)["text"], "v2")


if __name__ == "__main__":
    unittest.main()
