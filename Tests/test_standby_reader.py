"""The Standby reader (`bridge_diagnostics.py --kind standby`): its numbers against a small log worked out by hand."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import json
import re
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_diagnostics as diag

S = 1_798_100_000
A, B, LAB = ("%s2D2CEC2-01AF-4ADE-BEAE-23818A462428" % letter for letter in "ABC")


def row(arm, t, event, **fields):
    return {"received": S + t + 0.5, "arm": arm, "version": "1.1.1", "build": "101", "t": S + t, "e": event, **fields}


def beat(arm, t, up, batt, chg, stage2, looks, p50, p90, mem):
    return row(arm, t, "beat", up=up, batt=batt, chg=chg, stage2_pct=stage2, looks=looks, look_ms_p50=p50,
               look_ms_p90=p90, mem_mb=mem, state="listening")


def ear(recipe, out, ans, sham, *diffs):
    return row(LAB, 20000 + next(ear.clock), "ear", recipe=recipe, out=out, ans=ans, sham=sham, diffs=list(diffs),
               part=1)


ear.clock = iter(range(100))
LOG = [
    # Arming A: on for 3600 s, from its arm row to its disarm row. On the charger around the third beat.
    row(A, 0, "arm", recipe="par_mix", out="speaker", rate=48000, why="user"),
    beat(A, 600, 600, 90, False, 2, 10, 50, 70, 200),
    row(A, 700, "wake", score=-0.2, look=2, look_ms=61, variant=0, sent=True),
    beat(A, 1200, 1200, 89, False, 4, 30, 60, 90, 220),
    row(A, 1300, "wake", score=-0.39, look=5, look_ms=60, variant=1, sent=False),
    row(A, 1500, "pause", why="call"),
    row(A, 1560, "resume", step=0, ok=False, code=560557684),
    row(A, 1561, "resume", step=1, ok=True),
    beat(A, 1800, 1800, 95, True, 0, 0, 0, 0, 210),
    beat(A, 2400, 2400, 99, False, 1, 20, 55, 80, 205),
    beat(A, 3000, 3000, 98, False, 3, 5, 70, 95, 205),
    row(A, 3600, "disarm", why="user"),
    # Arming B: its arm row never arrived and the app was killed. Its beats say it was armed for 4200 s.
    beat(B, 10000, 600, 80, False, 50, 60, 100, 150, 260),
    row(B, 10100, "wake", score=-0.1, look=1, look_ms=99, variant=0, sent=True),
    row(B, 10200, "pause", why="interrupted"),
    row(B, 10201, "resume", step=0, ok=True),
    row(B, 10300, "stall", n=1),
    row(B, 10301, "restart", n=1),
    row(B, 10302, "error", code=560557684, fourcc="!int", at="engine"),
    row(B, 10303, "error", code=560557684, fourcc="!int", at="engine"),
    row(B, 10304, "error", code=-10875, at="arm"),
    beat(B, 13600, 4200, 76, False, 7.5, 0, 0, 0, 240),
    # The ear test runs under an id of its own and does not count as armed.
    ear("par_mix", "speaker", "same", False), ear("par_mix", "speaker", "same", False),
    ear("par_mix", "speaker", "click", False), ear("par_mix", "speaker", "different", False, "quieter", "thinner"),
    ear("par_mix", "speaker", "same", True), ear("par_mix", "speaker", "different", True, "quieter"),
    ear("par_mix_hq", "bt_a2dp", "same", False),
]
# Worked out by hand:
#   armed      A 3600 + B 4200 = 7800 s = 2.17 h
#   resumes    3 attempts, 2 worked = 66.7 %
#   battery    A 90>89 in 600 s, 99>98 in 600 s (the charger's pairs left out); B 80>76 in 3600 s:
#              6 % in 4800 s = 4.5 %/h
#   stage 2    A 600 s each of 2, 4, 0, 1, 3 %; B 3600 s of 7.5 %. B's first beat covers an unknown time and is left
#              out: (600 x 10 + 3600 x 7.5) / 6600 = 5.0 %. A plain mean would say 2.9.
#   look time  weighted by looks (125 in all, the middle is 62.5). p50: 50x10 55x20 60x30 70x5 = 65, so 70.
#              p90: 70x10 80x20 90x30 95x5 = 65, so 95.
#              A plain median, with the zeros of the two silent beats, would say 55 and 80.
WANT = {
    "rows": 29, "armings": 2, "builds": ["1.1.1 (101)"], "last": S + 20006, "hours_armed": 2.17,
    "wakes": {"count": 3, "sent": 2}, "pauses": {"call": 1, "interrupted": 1},
    "resumes": {"attempts": 3, "ok": 2, "success_pct": 66.7}, "battery": {"pct_per_hour": 4.5, "hours": 1.33},
    "stage2_pct": 5.0, "look_ms": {"p50": 70, "p90": 95}, "peak_mem_mb": 260,
    "errors": [{"at": "engine", "code": 560557684, "fourcc": "!int", "count": 2},
               {"at": "arm", "code": -10875, "fourcc": None, "count": 1}], "stalls": 1, "restarts": 1,
    "ear": [{"recipe": "par_mix", "out": "speaker",
             "real": {"same": 2, "click": 1, "different": 1, "diffs": {"quieter": 1, "thinner": 1}},
             "sham": {"same": 1, "click": 0, "different": 1, "diffs": {"quieter": 1}}},
            {"recipe": "par_mix_hq", "out": "bt_a2dp",
             "real": {"same": 1, "click": 0, "different": 0, "diffs": {}},
             "sham": {"same": 0, "click": 0, "different": 0, "diffs": {}}}],
    # B's arm row is missing: its first beat says that it was armed 600 s before it, at 9400.
    "interruptions": [
        {"t": S + 1500, "armed_for_s": 1500, "why": "call", "said": [], "tries": 2, "tried_s": [60, 61], "plan": None,
         "calls": [], "end": "back", "end_s": 61, "armed_again_s": None},
        {"t": S + 10200, "armed_for_s": 800, "why": "interrupted", "said": [], "tries": 1, "tried_s": [1, 1],
         "plan": None, "calls": [], "end": "back", "end_s": 1, "armed_again_s": None}],
}
TEXT = """
  hours armed      2.17
  wakes            3, 2 followed by a message
  pauses           call 1, interrupted 1
  resume attempts  3, 2 worked (66.7%)
  battery          4.5% per hour, over 1.33 h off the charger
  stage 2          5.0% of the time
  look time        p50 70 ms, p90 95 ms
  peak memory      260 MB
  errors           engine !int x2, arm -10875 x1; 1 stall, 1 restart

Interruptions
  AT+1500, armed for 25 min 0 s: call. Back after 1 min 1 s.
    what iOS said: not in these rows
    2 tries from 1 min 0 s to 1 min 1 s: worked
  AT+10200, armed for 13 min 20 s: interrupted. Back after 1 s.
    what iOS said: not in these rows
    1 try at 1 s: worked

Ear test answers (sham: nothing was changed)
  par_mix, speaker: same 2, click 1, different 1 (quieter 1, thinner 1) | sham: same 1, click 0, different 1 (quieter 1)
  par_mix_hq, bt_a2dp: same 1, click 0, different 0 | sham: none""".strip("\n")


def clock(text):
    """AT+<seconds> as the reader prints that moment on this Mac."""
    return re.sub(r"AT\+(\d+)", lambda m: time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(S + int(m[1]))), text)


# His phone on 2026-12-25, as build 101 told it: 77 minutes of listening, taken for 127 s, six tries, then the app opened.
MORNING = [
    row(A, 0, "arm", recipe="par_mix", out="speaker", rate=48000, why="foreground"),
    row(A, 4623, "pause", why="interrupted"),
    *[r for step, t in enumerate((4750, 4750, 4751, 4753, 4760, 4780)) for r in (
        row(A, t, "error", code=2003329396, fourcc="what", at="resume"),
        row(A, t, "error", code=2003329396, fourcc="what", at="resume"),
        row(A, t, "resume", step=step, ok=False, code=2003329396))],
    row(A, 4780, "pause", why="needs_foreground"),
    row(B, 5520, "arm", recipe="par_mix", out="speaker", rate=48000, why="foreground"),
]
MORNING_TEXT = """
Interruptions
  AT+4623, armed for 1 h 17 min: interrupted. Not back: gave up after 2 min 37 s, armed again after 14 min 57 s.
    what iOS said: not in these rows
    6 tries from 2 min 7 s to 2 min 37 s: 'what' (these rows do not say which call)""".strip("\n")


def around(since, left, other=False):
    return {"app": "background", "other": other, "since": since, "left": left}


def tried(t, step, call, code=None, ms=20, n=1, **more):
    said = {"ok": True} if code is None else {"ok": False, "code": code,
                                              "domain": "osstatus" if call == "activate" else "avfaudio"}
    return row(A, t, "try", n=n, step=step, call=call, ms=ms, order="activate_first", starts=3, deact="never",
               **around(t - 4623, 28), **said, **more)


# The same morning, as a phone would tell it that sends version 2. Its row about the first moment comes a second late.
MORNING_2 = [
    MORNING[0],
    row(A, 4623, "pause", why="interrupted", n=1),
    row(A, 4622, "intr", n=1, old="began", reason="default", new="inactive", src="system", why="default", **around(0, 999)),
    *[r for step, (t, ms) in enumerate(((4750, 12), (4750, 40), (4751, 9))) for r in (
        tried(t, step, "activate", ms=ms), tried(t, step, "start", 2003329396, ms=31 + step),
        row(A, t, "error", code=2003329396, fourcc="what", at="resume"),
        row(A, t, "resume", n=1, step=step, ok=False, code=2003329396))],
    row(A, 4751, "pause", why="needs_foreground", n=1),
    row(A, 4750, "intr", n=1, old="ended", resume=False, new="recommendation", rec="should_not_resume",
        **around(127, 28, other=True)),
    MORNING[-1],
]
MORNING_2_TEXT = """
Interruptions
  AT+4622, armed for 1 h 17 min: interrupted. Not back: gave up after 2 min 9 s, armed again after 14 min 58 s.
    iOS said at 0 s: began (default), iOS 27: inactive (system, default). app background, no other audio
    iOS said at 2 min 8 s: ended (no hint to resume), iOS 27: recommendation (should_not_resume). app background, other audio, 28 s of background time
    3 tries from 2 min 8 s to 2 min 9 s (activate_first, starts 3, deactivate never): activate ok x3 in 9 to 40 ms, start 'what' (avfaudio) x3 in 31 to 33 ms""".strip("\n")


class Reader(unittest.TestCase):
    def setUp(self):
        self.path = Path(self.enterContext(tempfile.TemporaryDirectory())) / "standby.jsonl"

    def run_reader(self, rows, *args, now=S + 86400):
        self.path.write_text("".join(json.dumps(r) + "\n" for r in rows) + '{"received": 1, "t"')  # cut off mid-write
        with patch.object(diag.time, "time", return_value=now), redirect_stdout(StringIO()) as out:
            self.assertEqual(0, diag.main(["--kind", "standby", "--path", str(self.path), *args]))
        return out.getvalue().rstrip("\n")

    def test_the_numbers_worked_out_by_hand(self):
        self.assertEqual(WANT, json.loads(self.run_reader(LOG, "--json")))
        head, _, body = self.run_reader(LOG).partition("\n")
        self.assertRegex(head, r"^Standby: 2 armings, 29 rows, last 20\d\d-\d\d-\d\d \d\d:\d\d, "
                               r"Prometheus 1\.1\.1 \(101\)$")
        self.assertEqual(clock(TEXT), body)

    def test_this_mornings_failure_in_one_glance(self):
        for rows, wanted in ((MORNING, MORNING_TEXT), (MORNING_2, MORNING_2_TEXT)):
            text = self.run_reader(rows)
            self.assertEqual(clock(wanted), text[text.index("Interruptions"):])
        [one] = json.loads(self.run_reader(MORNING_2, "--json"))["interruptions"]
        self.assertEqual([{"call": "activate", "said": "ok", "domain": None, "count": 3, "ms": [9, 40]},
                          {"call": "start", "said": "what", "domain": "avfaudio", "count": 3, "ms": [31, 33]}], one["calls"])
        self.assertEqual({"order": "activate_first", "starts": 3, "deact": "never"}, one["plan"])
        self.assertEqual(["began", "ended"], [said["old"] for said in one["said"]])

    def test_each_interruption_stands_by_itself(self):
        rows = [
            MORNING[0],
            # Held for a while, then free.
            row(A, 100, "pause", why="call", n=1), tried(160, 0, "activate", 561017449), row(A, 160, "resume", n=1, step=0, ok=False),
            tried(161, 1, "activate"), tried(161, 1, "start"), row(A, 161, "resume", n=1, step=1, ok=True),
            # The next one, and one more in the middle of its tries. Neither has an end in the log.
            row(A, 900, "pause", why="interrupted", n=2), tried(960, 0, "activate", -50, n=2),
            row(A, 970, "intr", n=3, new="inactive", src="system"), row(A, 990, "intr", n=3, old="ended", resume=True, suspended=True),
        ]
        text = self.run_reader(rows)
        self.assertEqual(clock("""
Interruptions
  AT+100, armed for 1 min 40 s: call. Back after 1 min 1 s.
    what iOS said: not in these rows
    2 tries from 1 min 0 s to 1 min 1 s (activate_first, starts 3, deactivate never): activate '!pri' (osstatus) x1 in 20 to 20 ms, activate ok x1 in 20 to 20 ms, start ok x1 in 20 to 20 ms
  AT+900, armed for 15 min 0 s: interrupted. No end in the log.
    what iOS said: not in these rows
    no try in these rows
  AT+970, armed for 16 min 10 s: microphone lost. No end in the log.
    iOS said at 0 s: iOS 27: inactive (system, no reason).
    iOS said at 20 s: ended (should resume), the app was suspended.
    no try in these rows""").strip("\n"), re.sub(r"(?m) +$", "", text[text.index("Interruptions"):]))

    def test_a_long_list_shows_the_newest(self):
        rows = [MORNING[0]] + [r for n in range(1, 21) for r in (
            row(A, 1000 * n, "pause", why="interrupted", n=n), row(A, 1000 * n + 5, "resume", n=n, step=0, ok=True))]
        text = self.run_reader(rows)
        self.assertIn("Interruptions (the last 12, 8 before them)", text)
        self.assertEqual(12, text.count("Back after 5 s"))
        self.assertEqual(20, len(json.loads(self.run_reader(rows, "--json"))["interruptions"]))

    def test_rows_of_version_1_are_told_apart_by_what_came_between(self):
        # He declined a call, and it listened on: that is not the beginning of what came an hour later.
        rows = [MORNING[0], row(A, 100, "pause", why="call"), row(A, 700, "beat", state="listening"),
                row(A, 3700, "pause", why="interrupted"), row(A, 3710, "resume", step=0, ok=True)]
        found = json.loads(self.run_reader(rows, "--json"))["interruptions"]
        self.assertEqual([(S + 100, "call", None), (S + 3700, "interrupted", "back")],
                         [(one["t"], one["why"], one["end"]) for one in found])

    def test_a_retried_post_counts_once_and_order_does_not_matter(self):
        again = [{**r, "received": r["received"] + 4} for r in LOG]
        self.assertEqual(WANT, json.loads(self.run_reader(LOG + again, "--json")))
        self.assertEqual(WANT, json.loads(self.run_reader(LOG[12:] + LOG[:12], "--json")))

    def test_battery_needs_two_beats_off_the_charger_in_one_arming(self):
        def level(arm, t, batt, chg):
            return beat(arm, t, t, batt, chg, 1, 1, 50, 60, 200)
        for name, rows in {
            "no beat": [LOG[0]],
            "one": [level(A, 600, 90, False)],
            "one and one charging": [level(A, 600, 90, False), level(A, 1200, 92, True)],
            "one in each arming": [level(A, 600, 90, False), level(B, 4200, 80, False)],
            "the charger between": [level(A, 600, 90, False), level(A, 1200, 95, True), level(A, 1800, 94, False)],
            "a charge between the beats": [level(A, 600, 90, False), level(A, 1200, 97, False)],
            "no level": [{k: v for k, v in level(A, t, 1, False).items() if k != "batt"} for t in (600, 1200)],
        }.items():
            with self.subTest(name):
                self.assertRegex(self.run_reader(rows), r"(?m)^  battery +not enough data$")
                self.assertEqual({"pct_per_hour": None, "hours": 0.0, "note": "not enough data"},
                                 json.loads(self.run_reader(rows, "--json"))["battery"])
        steady = [level(A, 600, 90, False), level(A, 4200, 90, False)]
        self.assertEqual({"pct_per_hour": 0.0, "hours": 1.0}, json.loads(self.run_reader(steady, "--json"))["battery"])
        # The phone can fail to read its level once: the beats around that one still make a pair.
        gap = [level(A, 0, 90, False), {k: v for k, v in level(A, 1800, 0, False).items() if k != "batt"},
               level(A, 3600, 87, False)]
        self.assertEqual({"pct_per_hour": 3.0, "hours": 1.0}, json.loads(self.run_reader(gap, "--json"))["battery"])

    def test_days_never_shows_more_hours_than_the_window_holds(self):
        # Armed for five days, still on. Asked for the last day, 600 s after its newest beat.
        now = S + 5 * 86400 + 600
        rows = [row(A, 0, "arm", why="user")] + [beat(A, t, t, 80, True, 2, 5, 50, 60, 200)
                                                 for t in range(3600, 5 * 86400 + 1, 3600)]
        day = json.loads(self.run_reader(rows, "--days", "1", "--json", now=now))
        self.assertEqual((23.83, 1, 24), (day["hours_armed"], day["armings"], day["rows"]))
        self.assertEqual(120.0, json.loads(self.run_reader(rows, "--json", now=now))["hours_armed"])

    def test_an_empty_or_thin_log_says_so(self):
        self.assertIn("No Standby diagnostics yet", self.run_reader([]))
        self.assertIn("No Standby diagnostics yet", self.run_reader(LOG, "--days", "1", now=S + 9 * 86400))
        self.path.unlink()
        with redirect_stdout(StringIO()) as out:
            self.assertEqual(0, diag.main(["--kind", "standby", "--path", str(self.path), "--json"]))
        empty = json.loads(out.getvalue())
        self.assertEqual(set(WANT), set(empty))
        self.assertEqual((0, 0, 0, None, [], []),
                         tuple(empty[key] for key in ("rows", "armings", "hours_armed", "last", "ear", "interruptions")))
        # Every field but `t` and `e` is optional.
        bare = [{k: v for k, v in row(A, n, event).items()} for n, event in enumerate(diag.STANDBY_EVENTS)]
        text = self.run_reader(bare)
        for line in ("wakes            1, 0 followed by a message", "resume attempts  1, 0 worked (0.0%)",
                     "stage 2          not enough data", "look time        not enough data",
                     "peak memory      not enough data", "pauses           unknown 1",
                     "errors           unknown without a code x1; 1 stall, 1 restart"):
            self.assertIn("\n  " + line, text)
        quiet = self.run_reader([row(A, 0, "arm")])
        for line in ("wakes            0, 0 followed by a message", "pauses           none", "resume attempts  none",
                     "errors           none; 0 stalls, 0 restarts"):
            self.assertIn("\n  " + line, quiet)


if __name__ == "__main__":
    unittest.main()
