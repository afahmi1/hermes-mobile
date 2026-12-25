"""Standby on the real bridge handler: hidden without the owner's switch, and what its two routes answer with it."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import json
import os
import time
import unittest
from contextlib import redirect_stdout
from io import StringIO
from unittest.mock import patch

from test_standby_diagnostics import ROWS, SAID, report, row
from test_voice_http import VoiceHTTPHarness

import bridge_diagnostics as diag
import bridge_standby as standby

LOG, CONFIG = "/m/diagnostics/standby", "/m/standby/config"
FEATURES = ["standby_v1", "standby_diagnostics_v1", "standby_config_v1", "standby_diagnostics_v2"]


class StandbyHTTP(VoiceHTTPHarness):
    def setUp(self):
        super().setUp()
        self.enterContext(patch.dict(os.environ))
        self.enterContext(patch("hm_project._service_env", return_value={}))  # not the service installed on this Mac
        self.switch(None)
        self.state = self.bridge.STATE_DIR
        self.log = self.state / "diagnostics" / "standby.jsonl"
        self.now = int(self.bridge.time.time())

    def switch(self, value):
        os.environ.pop("HERMES_MOBILE_STANDBY", None)
        if value is not None:
            os.environ["HERMES_MOBILE_STANDBY"] = value

    def features(self):
        self.clock.now += 5  # past the health cache
        return self.req("GET", "/m/capabilities")[1]["features"]

    def answer(self, method, path, body=None, who="phone"):
        """All a phone can see of an answer, but the date."""
        conn, response = self.exchange(method, path, body, who)
        try:
            return response.status, sorted(h for h in response.getheaders() if h[0] != "Date"), response.read()
        finally:
            response.close()
            conn.close()

    def rows(self, *events):
        return report(*[row(event, t=self.now) for event in events])

    def command(self, *argv):
        """Bridge/bridge_standby.py on this bridge's folder, while it runs."""
        with redirect_stdout(StringIO()), patch.dict(os.environ, HERMES_MOBILE_STATE_DIR=str(self.state)):
            self.assertEqual(0, standby.main(list(argv)), argv)

    def assert_both_routes_are_unknown(self, note):
        big = {**self.rows("arm"), "padding": "x" * (2 * diag.MAX_BODY)}  # an unknown route has no small limit either
        for path in (LOG, CONFIG):
            unknown = path.rsplit("/", 1)[0] + "/nothing"
            for method, body in (("GET", None), ("POST", None), ("POST", self.rows("arm")), ("POST", big),
                                 ("PUT", {}), ("DELETE", None)):
                for who in ("phone", None):
                    self.assertEqual(self.answer(method, unknown, body, who), self.answer(method, path, body, who),
                                     (note, method, path, who))
        self.assertEqual((404, {"error": "not found"}), self.req("POST", LOG, self.rows("arm")), note)
        self.assertEqual((404, {"error": "not found"}), self.req("GET", CONFIG), note)

    def test_the_features_need_the_switch_and_voice(self):
        without = self.features()
        self.assertIn("voice_v1", without)
        self.assertEqual([], [f for f in without if "standby" in f])
        for value in ("0", "", "true", "yes", "on", " 1", "11"):
            self.switch(value)
            self.assertEqual(without, self.features(), value)
        self.switch("1")
        shown = self.features()
        self.assertEqual(FEATURES, [f for f in shown if "standby" in f])
        self.assertEqual(without, [f for f in shown if f not in FEATURES])  # nothing else moved
        self.fake.loaded = False
        voiceless = self.features()
        self.assertEqual([], [f for f in voiceless if f == "voice_v1" or "standby" in f])
        self.fake.loaded = True
        self.assertEqual(shown, self.features())

    def test_without_the_switch_both_routes_are_unknown(self):
        (self.state / standby.FILE).write_text('{"threshold": -0.5}')
        for value in (None, "0"):
            self.switch(value)
            self.assert_both_routes_are_unknown(value)
        self.assertFalse(self.log.parent.exists())

    def test_the_command_turns_it_on_and_off_while_the_bridge_runs(self):
        without = self.features()
        self.assertEqual([], [f for f in without if "standby" in f])
        self.assert_both_routes_are_unknown("never on")
        for turn in (1, 2):
            self.command("on")
            shown = self.features()
            self.assertEqual(FEATURES, [f for f in shown if "standby" in f])
            self.assertEqual(without, [f for f in shown if f not in FEATURES])  # nothing else moved
            self.assertEqual((200, {"v": 1, "tuning": {}}), self.req("GET", CONFIG))
            self.assertEqual((200, {"ok": True}), self.req("POST", LOG, self.rows("arm")))
            self.assertEqual(413, self.req("POST", LOG, {**self.rows("arm"), "padding": "x" * diag.MAX_BODY})[0])
            self.assertEqual((401, 401), (self.req("GET", CONFIG, who=None)[0],
                                          self.req("POST", LOG, self.rows("arm"), who=None)[0]))
            self.command("clear")  # the tuning, not the switch
            self.assertEqual(shown, self.features())
            self.command("off")
            self.assertEqual(without, self.features())
            self.assert_both_routes_are_unknown(turn)
            self.assertEqual(turn, len(self.log.read_text().splitlines()))  # what came while it was off is not kept

    def test_the_flag_and_the_setting_do_not_need_each_other(self):
        for value, command, listed in (("0", "on", FEATURES), ("1", "on", FEATURES), ("1", "off", FEATURES),
                                       ("0", "off", [])):
            self.switch(value)
            self.command(command)
            self.assertEqual(listed, [f for f in self.features() if "standby" in f], (value, command))
            self.assertEqual(200 if listed else 404, self.req("GET", CONFIG)[0], (value, command))

    def test_the_phones_rows_reach_the_log(self):
        self.switch("1")
        self.assertEqual(401, self.req("POST", LOG, self.rows("arm"), who=None)[0])
        for bad in (self.rows("arm") | {"text": SAID}, report(row("arm", t=self.now, why=SAID)),
                    report(row("arm", t=1)), report(row("beat", t=self.now), {"t": self.now, "e": "heard"}), {}, []):
            self.assertEqual((400, {"error": "Not a standby diagnostics report."}), self.req("POST", LOG, bad))
        self.assertEqual(413, self.req("POST", LOG)[0])
        self.assertEqual(413, self.req("POST", LOG, {**self.rows("arm"), "padding": "x" * diag.MAX_BODY})[0])
        self.assertFalse(self.log.parent.exists())
        self.assertEqual((200, {"ok": True}), self.req("POST", LOG, self.rows(*ROWS)))
        kept = [json.loads(line) for line in self.log.read_text().splitlines()]
        self.assertEqual(list(ROWS), [line["e"] for line in kept])
        self.assertLess(abs(kept[0]["received"] - self.now), 60)
        wakes = [row("wake", t=self.now, look=100 + n) for n in range(diag.STANDBY_ROWS)]  # a full post
        self.assertEqual((200, {"ok": True}), self.req("POST", LOG, report(*wakes)))
        self.assertEqual((404, {"error": "not found"}), self.req("GET", LOG))
        self.assertEqual([self.log], list(self.log.parent.iterdir()))
        with redirect_stdout(StringIO()) as out, patch.dict(os.environ, HERMES_MOBILE_STATE_DIR=str(self.state)):
            self.assertEqual(0, diag.main(["--kind", "standby", "--json"]))  # finds the bridge's own folder
        said = json.loads(out.getvalue())
        self.assertEqual((35, 1, 25), (said["rows"], said["armings"], said["wakes"]["count"]))

    def test_the_tuning_the_phone_gets(self):
        self.switch("1")
        self.assertEqual(401, self.req("GET", CONFIG, who=None)[0])
        self.assertEqual((200, {"v": 1, "tuning": {}}), self.req("GET", CONFIG))
        with redirect_stdout(StringIO()), patch.dict(os.environ, HERMES_MOBILE_STATE_DIR=str(self.state)):
            self.assertEqual(0, standby.main(["set", "threshold=-0.5", "recipe=par_mix"]))
        tuned = {"threshold": -0.5, "recipe": "par_mix"}
        self.assertEqual((200, {"v": 1, "tuning": tuned}), self.req("GET", CONFIG))
        for saved in ('{"threshold": 3, "gate_open": 0.6, "phrase": "%s"}' % SAID,
                      '{"gate_open": 0.6, "recipe": "par_mix_hq"}', '{"gate_open": 0.6, "gate_close": 5}'):
            (self.state / standby.FILE).write_text(saved)
            self.assertEqual((200, {"v": 1, "tuning": {"gate_open": 0.6}}), self.req("GET", CONFIG), saved)
        for saved in ("{", '{"gate_open": 0.4, "gate_close": 0.4}', '{"gate_open": 0.3}', '{"gate_close": 0.6}'):
            (self.state / standby.FILE).write_text(saved)
            self.assertEqual((200, {"v": 1, "tuning": {}}), self.req("GET", CONFIG), saved)
        for method in ("POST", "PUT", "DELETE"):
            self.assertEqual(404, self.req(method, CONFIG, {})[0], method)

    def test_asking_for_the_tuning_warms_the_voice(self):
        """The phone asks when it arms and when it is opened: before he speaks, so the model is ready when he does."""
        for value, method, who, code in ((None, "GET", "phone", 404), ("1", "GET", None, 401), ("1", "POST", "phone", 404)):
            self.switch(value)
            self.assertEqual(code, self.req(method, CONFIG, {} if method == "POST" else None, who)[0])
        time.sleep(0.1)
        self.assertEqual(0, self.fake.warm_count())
        self.fake.cold_s = 1.0
        begin = time.monotonic()
        self.assertEqual((200, {"v": 1, "tuning": {}}), self.req("GET", CONFIG))
        self.assertLess(time.monotonic() - begin, 0.8)  # the answer does not wait for the model
        self.wait_for(lambda: self.fake.cold_s == 0)
        self.assertEqual(1, self.fake.warm_count())
        os.environ["PVOICE_URL"] = "not-an-http-url"
        self.assertEqual((200, {"v": 1, "tuning": {}}), self.req("GET", CONFIG))

    def test_a_silent_speech_service_loses_no_rows(self):
        """The features follow voice; the routes follow the switch, so a phone that is already armed keeps reporting."""
        self.fake.down = True
        for value, command in (("1", "off"), (None, "on")):
            self.switch(value)
            self.command(command)
            self.assertEqual([], [f for f in self.features() if "standby" in f], command)
            self.assertEqual((200, {"ok": True}), self.req("POST", LOG, self.rows("beat")), command)
            self.assertEqual(200, self.req("GET", CONFIG)[0], command)


if __name__ == "__main__":
    unittest.main()
