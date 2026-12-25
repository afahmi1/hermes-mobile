"""Scroll diagnostics: the phone's counts reach this Mac over real HTTP, are validated, and summarize per build."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import http.client
import json
import os
import stat
import sys
import tempfile
import threading
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_diagnostics as diag
import hermes_mobile_bridge as bridge


def report(**over):
    base = {"v": 1, "version": "1.0.3", "build": "81", "os": "27.2", "model": "iPhone17,1", "visits": 4,
            "gestures": 50, "fights": 0, "jumps": 1, "lost": 2, "restore": [30, 4, 1, 0],
            "moves": {"land": 6, "settle": 20, "restore": 35}, "hitch_ratio": 3.21}
    base.update(over)
    return base


class Validation(unittest.TestCase):
    def test_a_report_is_stored_without_extra_keys(self):
        out = diag.clean(report(chat="Plate J", text="secret"))
        self.assertNotIn("chat", out)
        self.assertNotIn("text", out)
        self.assertEqual({"land": 6, "settle": 20, "restore": 35}, out["moves"])

    def test_bad_reports_are_refused(self):
        for bad in (report(v=2), report(gestures=-1), report(gestures=True), report(moves={"teleport": 1}),
                    report(restore=[1, 2, 3]), report(model="x" * 80), report(version="1.0\n3"),
                    report(hitch_ratio="fast"), report(fights=10 ** 9), report(id="x y"), report(lost=-3), [], "report"):
            self.assertIsNone(diag.clean(bad), repr(bad)[:60])

    def test_summary_per_build_with_rates(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "d" / "scroll.jsonl"
            self.assertTrue(diag.store(path, report(build="80", jumps=6, restore=[10, 5, 4, 2]), now=100))
            self.assertTrue(diag.store(path, report(id="report-0001"), now=200))
            self.assertTrue(diag.store(path, report(id="report-0001"), now=250))  # sent again: counted once
            self.assertTrue(diag.store(path, report(hitch_ratio=None, lost=None), now=300))  # an older build
            self.assertFalse(diag.store(path, report(v=0), now=400))
            self.assertEqual(3, len(diag.read(path)))
            self.assertFalse(any("device" in e for e in diag.read(path)), "nothing that names the phone is kept")
            self.assertEqual(0o600, stat.S_IMODE(path.stat().st_mode))
            rows = diag.summarize(diag.read(path))
            self.assertEqual(["1.0.3 (81)", "1.0.3 (80)"], [r["build"] for r in rows])
            newest, older = rows
            self.assertEqual((2, 100, 2, 3.21), (newest["reports"], newest["gestures"], newest["jumps"],
                                                  newest["hitch_ratio"]))
            self.assertEqual(2.0, newest["jumps_per_100_gestures"])
            self.assertEqual(12.0, older["jumps_per_100_gestures"])
            self.assertEqual(12.0, older["big_restores_per_100_gestures"])
            text = diag.render(rows)
            self.assertIn("unexplained jumps 2 (2.00 per 100 gestures)", text)
            self.assertIn("iOS scroll hitches: 3.21 ms/s", text)
            self.assertIn("reader's row replaced under them 2", text)
            self.assertIn("No scroll diagnostics yet", diag.render([]))

    def test_id_cache_reloads_on_restart_and_replacement(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "scroll.jsonl"
            diag.store(path, report(id="report-first"))
            with patch.object(diag, "_recent_file", None), patch.object(diag, "read", wraps=diag.read) as read:
                for key in ("report-first", "report-next", "report-first"):
                    self.assertTrue(diag.store(path, report(id=key)))
                self.assertEqual(1, read.call_count)
                path.unlink()
                self.assertTrue(diag.store(path, report(id="report-first")))
                self.assertEqual(2, read.call_count)
            self.assertEqual(["report-first"], [row["id"] for row in diag.read(path)])

    def test_cli_resolves_profile_home_and_state_override(self):
        with patch.dict(os.environ, {"HERMES_HOME": "/bots/profiles/work"}, clear=True), patch("hm_project._service_env", return_value={}):
            self.assertEqual(Path("/bots/mobile/diagnostics/scroll.jsonl"), diag.default_path())
            os.environ["HERMES_MOBILE_STATE_DIR"] = "/special"
            self.assertEqual(Path("/special/diagnostics/scroll.jsonl"), diag.default_path())

    def test_the_file_stays_small(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(diag, "MAX_BYTES", 2000):
            path = Path(tmp) / "scroll.jsonl"
            for i in range(40):
                diag.store(path, report(visits=i), now=i)
            self.assertLess(path.stat().st_size, 2600)
            self.assertEqual(39, diag.read(path)[-1]["visits"])


class HTTPDiagnostics(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="diag-"))).resolve()
        self.state = self.tmp / "mobile"
        self.state.mkdir(mode=0o700)
        self.enterContext(patch.object(bridge, "STATE_DIR", self.state))
        self.token = bridge.make_token("phone one")
        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), bridge.H)
        self.srv.daemon_threads = True
        threading.Thread(target=self.srv.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.addCleanup(self.srv.server_close)
        self.addCleanup(self.srv.shutdown)

    def req(self, method, path, body=None, token=None):
        c = http.client.HTTPConnection("127.0.0.1", self.srv.server_address[1], timeout=10)
        h = {"Authorization": "Bearer " + token} if token else {}
        c.request(method, path, body=json.dumps(body).encode() if body is not None else None, headers=h)
        r = c.getresponse()
        out = r.read()
        c.close()
        return r.status, (json.loads(out) if out else None)

    def test_oversize_content_length_is_rejected_before_body_read(self):
        from contextlib import closing
        with closing(http.client.HTTPConnection("127.0.0.1", self.srv.server_port, timeout=2)) as connection:
            connection.putrequest("POST", "/m/diagnostics/scroll")
            connection.putheader("Authorization", "Bearer " + self.token)
            connection.putheader("Content-Length", str(diag.MAX_BODY + 1))
            connection.endheaders()
            self.assertEqual(413, connection.getresponse().status)

    def test_the_phone_reports_and_the_mac_keeps_it(self):
        self.assertIn("diagnostics_v1", self.req("GET", "/m/capabilities", token=self.token)[1]["features"])
        self.assertEqual(401, self.req("POST", "/m/diagnostics/scroll", report())[0])
        self.assertEqual(400, self.req("POST", "/m/diagnostics/scroll", report(v=9), token=self.token)[0])
        self.assertEqual((200, {"ok": True}), self.req("POST", "/m/diagnostics/scroll", report(), token=self.token))
        stored = diag.read(self.state / "diagnostics" / "scroll.jsonl")
        self.assertEqual(1, len(stored))
        self.assertEqual(50, stored[0]["gestures"])
        self.assertNotIn("device", stored[0])
        big = report(model="i" * 20, moves={"land": 1}, padding="x" * 5000)
        self.assertEqual(413, self.req("POST", "/m/diagnostics/scroll", big, token=self.token)[0])

    def test_voice_checkpoints_update_one_content_free_line(self):
        url = "/m/diagnostics/voice"
        body = {"v": 1, "id": "B2D2CEC2-01AF-4ADE-BEAE-23818A462428", "revision": 1, "ended": False,
                "version": "1.1.1", "build": "94", "stream_bytes": 48300, "frames": {"pcm": 5, "sentence_start": 1},
                "pcm_received_ms": 1000, "scheduled_ms": 1000, "played_ms": 600, "gate_mutes": 1, "gate_unmutes": 1,
                "gate_barges": 0, "gate_muted_ms": 120, "engine_starts": 2, "configuration_changes": 1,
                "interruptions": 0, "enqueue_dropped_not_running": 0, "route_changes": 0, "output_volume_pct": 60,
                "errors": {}, "routes": [{"at": "start", "input": ["microphone"], "output": ["speaker"],
                                         "volume_pct": 60, "name": "Private device name"}],
                "transcript": "Private transcript", "audio": "Private recording", "chat_id": "Private chat"}
        path = self.state / "diagnostics" / "voice.jsonl"
        self.assertEqual(401, self.req("POST", url, body)[0])
        for bad in ({"frames": {"Private transcript": 1}}, {"errors": {"stream_io": "Private error"}},
                    {"routes": [{**body["routes"][0], "output": ["Private port"]}]}, {"output_volume_pct": True}):
            self.assertEqual(400, self.req("POST", url, {**body, **bad}, token=self.token)[0])
        self.assertFalse(path.exists())
        self.assertEqual(413, self.req("POST", url, {**body, "padding": "x" * diag.MAX_BODY}, token=self.token)[0])
        self.assertEqual((200, {"ok": True}), self.req("POST", url, body, token=self.token))
        self.assertEqual(600, diag.read(path)[0]["played_ms"])
        final = {**body, "revision": 2, "ended": True, "played_ms": 1000}
        for snapshot in (final, body, final):
            self.assertEqual((200, {"ok": True}), self.req("POST", url, snapshot, token=self.token))
        self.assertEqual(0o600, stat.S_IMODE(path.stat().st_mode))
        self.assertNotIn("Private", path.read_text())
        [stored] = diag.read(path)
        self.assertEqual((2, True, 1000), (stored["revision"], stored["ended"], stored["played_ms"]))
        self.assertFalse((path.parent / "scroll.jsonl").exists())

        current = {k: v for k, v in body.items() if k not in ("gate_mutes", "gate_unmutes", "gate_muted_ms")}
        playback = {"underruns": 1, "rescheduled_ms": 700, "restarts_mid_reply": 1,
                    "echo_cancellation": False, "bluetooth_output": "a2dp", "headset_microphone_used": False}
        current.update(playback, id="9F4010CF-D729-4C64-91A5-44B6A58D3F7C", build="97")
        self.assertEqual(401, self.req("POST", url, current)[0])
        for bad in ({"underruns": True}, {"rescheduled_ms": -1}, {"restarts_mid_reply": 1.0},
                    {"echo_cancellation": 0}, {"bluetooth_output": "Private port"}, {"headset_microphone_used": "yes"}):
            self.assertEqual(400, self.req("POST", url, {**current, **bad}, token=self.token)[0])
        self.assertEqual((200, {"ok": True}), self.req("POST", url, current, token=self.token))
        from contextlib import redirect_stdout
        from io import StringIO
        with redirect_stdout(StringIO()) as output:
            self.assertEqual(0, diag.main(["--kind", "voice", "--path", str(path), "--json"]))
        old, new = json.loads(output.getvalue())
        self.assertEqual(120, old["gate_muted_ms"])
        self.assertNotIn("gate_muted_ms", new)
        self.assertEqual(playback, {k: new[k] for k in playback})
        self.assertNotIn("Private", path.read_text())

        # Build 99 adds what the recognizer's end-of-utterance did to hands-free turns. An older phone's row has
        # none of them; a wrong type is refused like any other count.
        self.assertFalse(any(key.startswith("eou_") for key in new))
        eou = {"eou_signals": 9, "eou_sends": 3, "eou_cancelled": 1, "eou_resumed": 0}
        report = {**current, **eou, "id": "6C1D2B7E-5A0F-4E0B-9B0A-3F2E1D0C9B8A", "build": "99"}
        for bad in ({"eou_sends": True}, {"eou_cancelled": -1}, {"eou_signals": 2.0}, {"eou_resumed": "1"}):
            self.assertEqual(400, self.req("POST", url, {**report, **bad}, token=self.token)[0])
        self.assertEqual((200, {"ok": True}), self.req("POST", url, report, token=self.token))
        stored = diag.read(path)[-1]
        self.assertEqual(("99", eou), (stored["build"], {k: stored[k] for k in eou}))

        # Build 100 adds the drafts counters (contract v1.4). Build 99's row has none; a wrong type is refused.
        self.assertFalse(any(key.startswith("drafts_") for key in stored))
        drafts = {"drafts_sent": 4, "drafts_cancelled": 2, "drafts_attached": 1}
        report = {**report, **drafts, "id": "7D2E3C8F-6B1A-4F1C-8C1B-4A3F2E1D0C9B", "build": "100"}
        for bad in ({"drafts_sent": True}, {"drafts_cancelled": -1}, {"drafts_attached": 1.5}, {"drafts_sent": "4"}):
            self.assertEqual(400, self.req("POST", url, {**report, **bad}, token=self.token)[0])
        self.assertEqual((200, {"ok": True}), self.req("POST", url, report, token=self.token))
        stored = diag.read(path)[-1]
        self.assertEqual(("100", drafts, eou), (stored["build"], {k: stored[k] for k in drafts}, {k: stored[k] for k in eou}))


class DroppedConnections(unittest.TestCase):
    """A phone that hangs up is not a bridge failure: no traceback, no "failed" line, no reply into the void."""

    def raised(self, exc_type, frame_file):
        code = compile("def write():\n    raise exc_type('gone')\nwrite()", frame_file, "exec")
        try:
            exec(code, {"exc_type": exc_type})
        except Exception as exc:
            return exc

    def test_only_the_phone_side_writer_counts_as_gone(self):
        self.assertTrue(bridge.client_went_away(self.raised(BrokenPipeError, "/lib/python3/socketserver.py")))
        self.assertTrue(bridge.client_went_away(self.raised(ConnectionResetError, "/lib/python3/socketserver.py")))
        # The gateway dropping the bridge's own connection is a real failure the phone must hear about.
        self.assertFalse(bridge.client_went_away(self.raised(ConnectionResetError, "/site/websockets/client.py")))
        self.assertFalse(bridge.client_went_away(self.raised(ValueError, "/lib/python3/socketserver.py")))

    def test_the_server_stays_quiet_about_resets_and_loud_about_bugs(self):
        import contextlib, io
        srv = bridge.Server(("127.0.0.1", 0), bridge.H)
        self.addCleanup(srv.server_close)
        for exc, loud in ((ConnectionResetError("reset"), False), (BrokenPipeError("pipe"), False),
                          (RuntimeError("a real bug"), True)):
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                try:
                    raise exc
                except Exception:
                    srv.handle_error(None, ("127.0.0.1", 1))
            self.assertEqual(loud, "Traceback" in err.getvalue(), repr(exc))


class VoiceLatency(unittest.TestCase):
    def row(self, text, sent, pcm, phone, *, at="2026-12-20T10:00:00.000Z"):
        return {"v": 1, "started_at": at, "tools": 0, "reply_chars": 9, "sentences": 1,
                "ms": {"request_received": 0, "gateway_connected": 5, "prompt_submitted": 40, "first_event": 60,
                       "first_text_delta": text, "first_sentence_ready": sent, "speech_request_sent": sent + 1,
                       "speech_first_pcm": pcm, "phone_first_pcm_written": phone, "turn_finished": phone + 50}}

    def test_reader_table_has_a_warm_column(self):
        from contextlib import redirect_stdout
        from io import StringIO
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "scratch.jsonl"
            warmed = {**self.row(1000, 1100, 1500, 1520), "speech_warm": "warmed", "speech_warm_ms": 42}
            path.write_text(json.dumps(warmed) + "\n" + json.dumps(self.row(1, 2, 3, 4)) + "\n")
            with redirect_stdout(StringIO()) as out:
                diag.main(["--kind", "voice-latency", "--path", str(path), "--days", "36500"])
        self.assertIn(" warm ", out.getvalue())
        self.assertIn("warmed 42", out.getvalue())

    def test_reader_names_the_replies_without_sound(self):
        from contextlib import redirect_stdout
        from io import StringIO
        spoken = {**self.row(1000, 1100, 1500, 1520), "phone_pcm": "written"}
        lost = {**self.row(1000, 1100, 1500, 1520), "phone_pcm": "none", "sentences": 0}
        rows = [spoken, lost, {**lost, "speech_error": "timeout", "speech_warm": "timeout"}, {**lost, "reply_chars": 0},
                {**spoken, "speech_error": "timeout"}, {**lost, "speech_error": "I can hear you."}]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "scratch.jsonl"

            def table(rows):
                path.write_text("".join(json.dumps(r) + "\n" for r in rows))
                with redirect_stdout(StringIO()) as out:
                    diag.main(["--kind", "voice-latency", "--path", str(path), "--days", "36500"])
                lines = out.getvalue().splitlines()
                head = lines[2].split()  # "started (UTC)" is two words, and so is the time below it
                return [dict(zip(head, line.split())) for line in lines[3:3 + len(rows)]], lines[-1]
            cells, last = table(rows)
            self.assertEqual(["-", "?", "timeout", "-", "timeout", "?"], [c["unspoken"] for c in cells])
            self.assertEqual("timeout", cells[2]["warm"])
            self.assertEqual("Replies not spoken, or cut short: ? 2, timeout 2", last)
            self.assertEqual("Replies not spoken, or cut short: none", table([spoken])[1])

    def test_reader_prints_rows_medians_and_worst_from_a_fixture(self):
        from contextlib import redirect_stdout
        from io import StringIO
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "scratch.jsonl"
            rows = [self.row(1000, 1100, 1500, 1520), self.row(2000, 2300, 3000, 3050), self.row(3000, 3100, 3600, 3610)]
            rows.append({"v": 1, "started_at": "2026-12-20T10:01:00.000Z", "ms": {"request_received": 0, "first_event": 70}})
            path.write_text("".join(json.dumps(r) + "\n" for r in rows) + "not json\n")
            with redirect_stdout(StringIO()) as out:
                self.assertEqual(0, diag.main(["--kind", "voice-latency", "--path", str(path), "--days", "36500"]))
        text = out.getvalue()
        self.assertIn("ph_written", text)
        self.assertIn("12-20 10:00:00", text)
        line = {l.split("  median")[0].strip(): l for l in text.splitlines() if "median" in l}
        # request_received -> first_text_delta: 1000, 2000, 3000
        self.assertRegex(line["request_received -> first_text_delta"], r"median 2000  worst 3000  \(n=3\)")
        self.assertRegex(line["first_text_delta -> first_sentence_ready"], r"median 100  worst 300  \(n=3\)")
        self.assertRegex(line["first_sentence_ready -> speech_first_pcm"], r"median 500  worst 700")
        self.assertRegex(line["speech_first_pcm -> phone_first_pcm_written"], r"median 20  worst 50")
        self.assertRegex(line["request_received -> phone_first_pcm_written"], r"median 3050  worst 3610")

    def test_reader_shows_only_the_last_20_and_survives_an_empty_or_missing_file(self):
        from contextlib import redirect_stdout
        from io import StringIO
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "none.jsonl"
            with redirect_stdout(StringIO()) as out:
                self.assertEqual(0, diag.main(["--kind", "voice-latency", "--path", str(path)]))
            self.assertIn("No voice latency rows", out.getvalue())
            for i in range(25):
                diag.append_latency(path, self.row(100 + i, 200, 300, 400, at="2026-12-20T10:%02d:00.000Z" % i))
            self.assertEqual(0o600, stat.S_IMODE(path.stat().st_mode))
            with redirect_stdout(StringIO()) as out:
                diag.main(["--kind", "voice-latency", "--path", str(path), "--days", "36500"])
            self.assertEqual(20, sum(1 for l in out.getvalue().splitlines() if l.startswith("12-20 ")))
            self.assertIn("(n=20)", out.getvalue())

    def test_writes_are_bounded_and_safe_across_threads(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(diag, "LATENCY_MAX_BYTES", 4000):
            path = Path(tmp) / "bounded.jsonl"
            pool = [threading.Thread(target=lambda: [diag.append_latency(path, self.row(1, 2, 3, 4)) for _ in range(30)])
                    for _ in range(4)]
            [t.start() for t in pool]
            [t.join() for t in pool]
            self.assertLessEqual(path.stat().st_size, 4000 + 400)
            self.assertTrue(all(json.loads(l)["v"] == 1 for l in path.read_text().splitlines()))


if __name__ == "__main__":
    unittest.main()
