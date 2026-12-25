"""Standby diagnostics (docs/voice/STANDBY.md, section 10): which rows the bridge takes from the phone, and how it keeps
them. The lists below are the contract's, written out, so a change in the bridge's own lists fails here."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import json
import stat
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_diagnostics as diag
from test_diagnostics import report as scroll_report

NOW = 1_798_160_400.25  # the bridge's clock in these tests
T = int(NOW)
ARM = "B2D2CEC2-01AF-4ADE-BEAE-23818A462428"
SAID = "hey prometheus what is on my calendar"  # must never get through, wherever it is put
# One full row of every event in the contract.
ROWS = {
    "arm": {"recipe": "par_mix", "out": "speaker", "in": "mic_builtin", "rate": 48000, "why": "user"},
    "disarm": {"why": "signed_out"},
    "pause": {"why": "needs_foreground"},
    "resume": {"step": 5, "ok": False, "code": -50},
    "wake": {"score": -0.312, "look": 3, "look_ms": 61, "variant": 0, "sent": True},
    "conv": {"why": "no_speech", "turns": 0, "secs": 6},
    "stall": {"n": 1},
    "restart": {"n": 2},
    "error": {"code": 560557684, "fourcc": "!int", "at": "engine"},
    "beat": {"up": 600, "batt": 88, "chg": False, "therm": "nominal", "lpm": False, "gate_pct": 12, "looks": 40,
             "look_ms_p50": 58, "look_ms_p90": 74, "stage2_pct": 1, "bufs": 41_000_000, "zero_bufs": 0,
             "out": "speaker", "other": True, "mem_mb": 212, "wakes": 0, "state": "listening"},
    "ear": {"recipe": "par_mix_hq", "ans": "different", "diffs": ["quieter", "bt_quality"], "sham": False, "part": 2,
            "out": "bt_a2dp"},
}
PORTS = ("speaker receiver headphones bt_a2dp bt_hfp bt_le airplay carplay usb hdmi line mic_builtin mic_headset "
         "mic_bt other").split()
WORDS = {
    ("arm", "out"): PORTS, ("arm", "in"): PORTS, ("beat", "out"): PORTS, ("ear", "out"): PORTS,
    ("arm", "why"): ["user", "foreground", "intent"],
    ("disarm", "why"): ["user", "signed_out", "gateway", "not_ready", "failed"],
    ("pause", "why"): ["interrupted", "call", "needs_foreground", "borrower"],
    ("conv", "why"): ["silence", "goodbye", "no_speech", "error", "user", "interrupted"],
    ("error", "at"): ["arm", "engine", "resume", "detector", "conversation", "play"],
    ("beat", "therm"): ["nominal", "fair", "serious", "critical"],
    ("beat", "state"): ["off", "arming", "listening", "conversation", "paused", "failed"],
    ("ear", "ans"): ["same", "click", "different"],
}
DIFFS = ["quieter", "thinner", "earpiece", "bt_quality", "paused"]
LIMITS = {  # (lowest, highest) allowed; one step outside is refused
    ("resume", "step"): (0, 5), ("ear", "part"): (1, 2), ("beat", "batt"): (0, 100), ("beat", "gate_pct"): (0, 100),
    ("beat", "stage2_pct"): (0, 100), ("wake", "score"): (-100, 0), ("wake", "look_ms"): (0, 60000),
    ("beat", "look_ms_p50"): (0, 60000), ("beat", "look_ms_p90"): (0, 60000),
    ("resume", "code"): (-2 ** 63, 2 ** 63 - 1), ("error", "code"): (-2 ** 63, 2 ** 63 - 1),
}
# What version 2 adds (docs/voice/bridge.md, "Version 2").
REASONS = ["default", "app_was_suspended", "built_in_mic_muted", "scene_was_backgrounded", "route_disconnected",
           "device_unauthenticated", "other"]
AROUND = {"app": "background", "other": True, "since": 127, "left": 28}
ADDED = {
    "intr": {"n": 1, "old": "ended", "new": "recommendation", "reason": "default", "resume": True, "suspended": False,
             "src": "system", "why": "default", "rec": "should_resume", **AROUND},
    "try": {"n": 1, "step": 2, "call": "start", "ok": False, "code": 2003329396, "domain": "avfaudio", "ms": 38,
            "order": "activate_first", "starts": 3, "deact": "never", **AROUND},
}
ADDED_WORDS = {
    ("intr", "old"): ["began", "ended"], ("intr", "new"): ["inactive", "recommendation"],
    ("intr", "reason"): REASONS, ("intr", "why"): REASONS, ("intr", "src"): ["app", "system", "other"],
    ("intr", "rec"): ["should_resume", "should_not_resume", "other"],
    ("intr", "app"): ["active", "inactive", "background"], ("try", "app"): ["active", "inactive", "background"],
    ("try", "call"): ["activate", "start", "deactivate"], ("try", "domain"): ["avfaudio", "osstatus", "other"],
    ("try", "order"): ["activate_first", "engine_first"], ("try", "deact"): ["never", "after_failed_start"],
}
ADDED_LIMITS = {("try", "step"): (0, 5), ("try", "starts"): (1, 6), ("try", "ms"): (0, 60000),
                ("try", "code"): (-2 ** 63, 2 ** 63 - 1), ("intr", "left"): (0, 999), ("try", "left"): (0, 999),
                ("intr", "since"): (0, 86400), ("try", "since"): (0, 86400), ("intr", "n"): (0, 10 ** 10),
                ("try", "n"): (0, 10 ** 10)}
NOT_NEGATIVE = [("arm", "rate"), ("wake", "look"), ("wake", "variant"), ("conv", "turns"), ("conv", "secs"),
                ("stall", "n"), ("restart", "n"), ("beat", "up"), ("beat", "looks"), ("beat", "bufs"),
                ("beat", "zero_bufs"), ("beat", "mem_mb"), ("beat", "wakes")]


def row(event, **over):
    return {"t": T, "e": event, **{**ROWS, **ADDED}[event], **over}


def report(*rows, **over):
    return {"v": 1, "arm": ARM, "version": "1.1.1", "build": "101", "rows": list(rows), **over}


class Rows(unittest.TestCase):
    def taken(self, *rows, **over):
        return diag.clean_standby(report(*rows, **over), NOW)

    def test_the_bridge_lists_nothing_the_contract_does_not(self):
        self.assertEqual({event: set(fields) for event, fields in ROWS.items()},
                         {event: set(rules) for event, rules in diag.STANDBY_EVENTS.items()})
        listed = {(event, field): rule for event, rules in diag.STANDBY_EVENTS.items()
                  for field, rule in rules.items()}
        self.assertEqual({key: set(words) for key, words in WORDS.items()},
                         {key: set(rule) for key, rule in listed.items() if isinstance(rule, frozenset)})
        self.assertEqual({("ear", "diffs"): [set(DIFFS)]},
                         {key: [set(words) for words in rule] for key, rule in listed.items()
                          if isinstance(rule, list)})

    def test_every_event_of_the_contract_is_taken_whole(self):
        self.assertEqual(set(ROWS), {"arm", "disarm", "pause", "resume", "wake", "conv", "stall", "restart", "error",
                                     "beat", "ear"})
        for event in ROWS:
            with self.subTest(event=event):
                [kept] = self.taken(row(event))
                self.assertEqual({"received": NOW, "arm": ARM, "version": "1.1.1", "build": "101", **row(event)}, kept)
                self.assertTrue(self.taken({"t": T, "e": event}), "every field is optional")
                for field in ROWS[event]:
                    self.assertTrue(self.taken({"t": T, "e": event, field: ROWS[event][field]}), field)

    def test_every_listed_word_is_taken_and_no_other(self):
        for (event, field), words in WORDS.items():
            for word in words:
                self.assertTrue(self.taken(row(event, **{field: word})), (event, field, word))
            others = {w for listed in WORDS.values() for w in listed} | set(DIFFS)
            for word in sorted(others - set(words)) + ["", words[0].upper(), words[0] + "\n", words[0] + " ", SAID]:
                self.assertIsNone(self.taken(row(event, **{field: word})), (event, field, word))
        for diffs in ([], DIFFS, *([word] for word in DIFFS)):
            self.assertTrue(self.taken(row("ear", diffs=diffs)), diffs)
        for diffs in (["louder"], [SAID], ["quieter", 1], [["quieter"]], "quieter", {"quieter": 1}, ["quieter"] * 6):
            self.assertIsNone(self.taken(row("ear", diffs=diffs)), diffs)

    def test_numbers_stay_inside_their_limits(self):
        for (event, field), (low, high) in LIMITS.items():
            for value in (low, high):
                self.assertTrue(self.taken(row(event, **{field: value})), (event, field, value))
            for value in (low - 1, high + 1, float("nan"), float("inf"), 10 ** 30):
                self.assertIsNone(self.taken(row(event, **{field: value})), (event, field, value))
        for event, field in NOT_NEGATIVE:
            self.assertTrue(self.taken(row(event, **{field: 0})), (event, field))
            for value in (-1, 10 ** 30):
                self.assertIsNone(self.taken(row(event, **{field: value})), (event, field, value))
        # The phone writes a score of -1.0 as -1, and a month's arming counts hundreds of millions of tap buffers.
        self.assertTrue(self.taken(row("wake", score=-1)))
        self.assertTrue(self.taken(row("beat", bufs=300_000_000, up=30 * 86400)))

    def test_the_wrong_type_refuses_the_report(self):
        for event, fields in ROWS.items():
            for field, good in fields.items():
                wrong = [None, {}, {"a": 1}, [[]], SAID]
                wrong += [0, 1, "true"] if isinstance(good, bool) else [True, False]
                if isinstance(good, (int, float)):
                    wrong += [str(good), [good]]
                for value in wrong:
                    self.assertIsNone(self.taken(row(event, **{field: value})), (event, field, value))
        for event, field in (("resume", "step"), ("resume", "code"), ("error", "code"), ("ear", "part"), ("stall", "n"),
                             ("restart", "n"), ("conv", "turns"), ("wake", "variant"), ("beat", "wakes")):
            self.assertIsNone(self.taken(row(event, **{field: 1.0})), (event, field, "a count is a whole number"))

    def test_unknown_events_and_fields_refuse_the_report(self):
        for event in ("heard", "ARM", "arm ", "", SAID, None, 1, ["arm"], {"arm": 1}):
            self.assertIsNone(self.taken({"t": T, "e": event}), event)
        self.assertIsNone(self.taken({"t": T}))
        for event in ROWS:
            for field, value in (("text", SAID), ("phrase", "hey"), ("device", "his AirPods"), ("received", 1),
                                 ("v", 1), ("version", "1.1.1"), ("T", T)):
                self.assertIsNone(self.taken(row(event, **{field: value})), (event, field))
            for other in ROWS:  # a field belongs to its own events only
                for field in set(ROWS[other]) - set(ROWS[event]):
                    self.assertIsNone(self.taken(row(event, **{field: ROWS[other][field]})), (event, field))
        self.assertIsNone(self.taken(row("arm"), row("wake"), row("wake", text=SAID)), "one bad row refuses them all")
        for bad in (None, [], "arm", 1):
            self.assertIsNone(self.taken(row("arm"), bad))

    def test_the_time_is_a_whole_second_within_a_day_of_now(self):
        for t in (T, T - 86400, T + 86400):
            self.assertTrue(self.taken(row("stall", t=t)), t)
        for t in (T - 86402, T + 86402, 0, -1, None, True, float(T), str(T), [T]):
            self.assertIsNone(self.taken(row("stall", t=t)), t)
        self.assertIsNone(self.taken({"e": "stall", "n": 1}))

    def test_the_two_free_strings_have_a_shape(self):
        for good in ("par_mix", "a", "9", "a" * 24):
            self.assertTrue(self.taken(row("arm", recipe=good)), good)
            self.assertTrue(self.taken(row("ear", recipe=good)), good)
        for bad in ("", "a" * 25, "Par_mix", "par-mix", "par mix", "par_mix\n", "pär", "٣", SAID):
            self.assertIsNone(self.taken(row("arm", recipe=bad)), bad)
        for good in ("!int", "what", "!rec", "a b~"):
            self.assertTrue(self.taken(row("error", fourcc=good)), good)
        for bad in ("", "abc", "abcde", "abc\n", "abc\x7f", "abcé", "\x00abc", SAID):
            self.assertIsNone(self.taken(row("error", fourcc=bad)), bad)

    def test_the_envelope(self):
        good = report(row("arm"))
        self.assertTrue(diag.clean_standby(good, NOW))
        self.assertTrue(diag.clean_standby({**good, "arm": ARM.lower(), "version": "unknown", "build": "unknown"}, NOW))
        for bad in ({"v": 3}, {"v": 0}, {"v": True}, {"v": 1.0}, {"v": "1"}, {"arm": "one"}, {"arm": ARM + "\n"}, {"arm": None},
                    {"version": SAID}, {"version": ""}, {"version": "1.1\n"}, {"build": 101}, {"build": "x" * 8},
                    {"rows": []}, {"rows": {}}, {"rows": None}, {"rows": "arm"}, {"text": SAID}, {"id": ARM}):
            self.assertIsNone(diag.clean_standby({**good, **bad}, NOW), bad)
        for key in good:
            self.assertIsNone(diag.clean_standby({k: v for k, v in good.items() if k != key}, NOW), key)
        for bad in (None, [], [good], "report", 1):
            self.assertIsNone(diag.clean_standby(bad, NOW))
        self.assertEqual(24, len(self.taken(*[row("stall", n=n) for n in range(24)])))
        self.assertIsNone(self.taken(*[row("stall", n=n) for n in range(25)]))


class Version2(unittest.TestCase):
    """A phone sends these to a bridge that lists standby_diagnostics_v2, in a report that says so itself."""

    def taken(self, *rows, v=2):
        return diag.clean_standby(report(*rows, v=v), NOW)

    def test_a_report_of_version_1_stays_what_it_was(self):
        for event in ADDED:
            self.assertIsNone(self.taken(row(event), v=1), event)
        self.assertIsNone(self.taken(row("pause", n=1), v=1))
        self.assertIsNone(self.taken(row("resume", n=1), v=1))
        self.assertIsNone(self.taken(row("conv", why="no_audio"), v=1))
        self.assertIsNone(self.taken(row("stall"), row("try"), v=1), "one new row refuses the whole report")
        # And version 2 takes all of version 1.
        self.assertEqual(self.taken(*map(row, ROWS), v=1), self.taken(*map(row, ROWS)))

    def test_the_new_rows_are_taken_whole(self):
        for event in ADDED:
            [kept] = self.taken(row(event))
            self.assertEqual({"received": NOW, "arm": ARM, "version": "1.1.1", "build": "101", **row(event)}, kept)
            self.assertTrue(self.taken({"t": T, "e": event}), "every field is optional")
            for field in ADDED[event]:
                self.assertTrue(self.taken({"t": T, "e": event, field: ADDED[event][field]}), field)
        self.assertEqual({event: set(fields) for event, fields in ADDED.items()},
                         {event: set(diag.STANDBY_ADDED[event]) for event in ADDED})
        for more in (row("pause", n=1), row("resume", n=2), row("conv", why="no_audio")):
            self.assertTrue(self.taken(more), more)

    def test_a_word_outside_the_lists_refuses_the_report(self):
        listed = {(event, field): rule for event in ADDED for field, rule in diag.STANDBY_ADDED[event].items()
                  if isinstance(rule, frozenset)}
        self.assertEqual({key: set(words) for key, words in ADDED_WORDS.items()}, {k: set(r) for k, r in listed.items()})
        others = {word for words in ADDED_WORDS.values() for word in words}
        for (event, field), words in ADDED_WORDS.items():
            for word in words:
                self.assertTrue(self.taken(row(event, **{field: word})), (event, field, word))
            for word in sorted(others - set(words)) + ["", words[0].upper(), words[0] + " ", SAID, "com.apple.siri"]:
                self.assertIsNone(self.taken(row(event, **{field: word})), (event, field, word))
        for event, field in (("intr", "text"), ("try", "error"), ("intr", "call"), ("try", "rec"), ("wake", "n"),
                             ("conv", "n"), ("pause", "since")):
            self.assertIsNone(self.taken(row(event, **{field: 1})), (event, field))
        self.assertIsNone(self.taken(row("conv", why="unspoken")))

    def test_numbers_and_types(self):
        for (event, field), (low, high) in ADDED_LIMITS.items():
            for value in (low, high):
                self.assertTrue(self.taken(row(event, **{field: value})), (event, field, value))
            for value in (low - 1, high + 1, float("nan"), True, None, "1", [1]):
                self.assertIsNone(self.taken(row(event, **{field: value})), (event, field, value))
            if field != "ms":
                self.assertIsNone(self.taken(row(event, **{field: 1.0})), (event, field, "a whole number"))
        for event, field in (("intr", "resume"), ("intr", "suspended"), ("intr", "other"), ("try", "ok"), ("try", "other")):
            for value in (0, 1, "true", None):
                self.assertIsNone(self.taken(row(event, **{field: value})), (event, field, value))


class Log(unittest.TestCase):
    def setUp(self):
        self.path = Path(self.enterContext(tempfile.TemporaryDirectory())) / "diagnostics" / "standby.jsonl"

    def store(self, *rows, now=NOW, **over):
        return diag.store(self.path, report(*rows, **over), now=now, kind="standby")

    def lines(self):
        return [json.loads(line) for line in self.path.read_text().splitlines()]

    def test_one_line_per_row_in_order_with_what_the_bridge_knows(self):
        self.assertTrue(self.store(*[row(event) for event in ROWS]))
        self.assertTrue(self.store(row("stall", t=T + 9, n=7), now=NOW + 10, build="102"))
        lines = self.lines()
        self.assertEqual([*ROWS, "stall"], [line["e"] for line in lines])
        for event, line in zip(ROWS, lines):
            self.assertEqual({"received": NOW, "arm": ARM, "version": "1.1.1", "build": "101", **row(event)}, line)
        # An error row has an `at` of its own, so the time the bridge adds cannot be called that here.
        self.assertEqual("engine", next(line for line in lines if line["e"] == "error")["at"])
        self.assertEqual((NOW + 10, "102", T + 9), tuple(lines[-1][key] for key in ("received", "build", "t")))
        self.assertEqual(0o600, stat.S_IMODE(self.path.stat().st_mode))
        self.assertEqual([self.path], list(self.path.parent.iterdir()))

    def test_a_refused_report_writes_nothing(self):
        self.assertFalse(self.store(row("arm"), row("wake", text=SAID)))
        self.assertFalse(self.path.parent.exists())
        self.assertTrue(self.store(row("arm")))
        before = self.path.read_bytes()
        self.assertFalse(self.store(row("beat"), row("beat", state=SAID)))
        self.assertEqual(before, self.path.read_bytes())

    def test_the_file_stays_small_and_keeps_the_newest_rows(self):
        with patch.object(diag, "STANDBY_MAX_BYTES", 4000):
            for n in range(60):
                self.assertTrue(self.store(row("beat", up=n), row("stall", n=n)))
                self.assertLessEqual(self.path.stat().st_size, 4000)
        lines = self.lines()  # every line is whole
        self.assertEqual((59, 59), (lines[-2]["up"], lines[-1]["n"]))
        self.assertGreater(len(lines), 4)
        self.assertEqual([self.path], list(self.path.parent.iterdir()))
        self.assertEqual(0o600, stat.S_IMODE(self.path.stat().st_mode))

    def test_this_log_has_4_mb_and_the_other_kinds_keep_their_512_kb(self):
        voice = {"v": 1, "id": ARM, "revision": 1, "ended": True, "version": "1.1.1", "build": "101", "routes": [],
                 "frames": {}, "errors": {}, **dict.fromkeys(diag._VOICE_COUNTS, 0)}
        self.path.parent.mkdir()
        for kind, cap, sent in (("standby", 4 * 1024 * 1024, report(row("stall"))),
                                ("scroll", 512 * 1024, scroll_report()), ("voice", 512 * 1024, voice)):
            path = self.path.with_name(kind + ".jsonl")
            full = ['{"n":"%06d","pad":"%s"}\n' % (n, "x" * 1000) for n in range(cap // 1024)]
            self.assertEqual(cap, sum(map(len, full)))
            # With room for one more row all of it stays. One row past the cap, and the newer half does.
            for held, kept in ((full[1:], full[1:]), (full, full[len(full) // 2:])):
                path.write_text("".join(held))
                self.assertTrue(diag.store(path, sent, now=NOW, kind=kind))
                *old, new = path.read_text().splitlines(keepends=True)
                self.assertTrue(old == kept, (kind, len(held), len(kept), len(old)))  # assertEqual would print 4 MB
                self.assertNotIn("pad", new)


if __name__ == "__main__":
    unittest.main()
