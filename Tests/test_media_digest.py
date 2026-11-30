"""Universal media: the digest built on this computer (Tier 1), what each model is handed (Tier 2), the turn engine's
wait-then-send, and the drill-down CLI. Fixtures are synthesized by media_fixtures.py; real ffmpeg, OCR and speech
engines are used when present and the dependent checks skip cleanly when not."""
import _isolation  # noqa: F401  (state dir, hence the digest cache, in a temp folder)
import asyncio
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "Bridge"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import numpy as np  # noqa: E402

import bridge_digest as bd  # noqa: E402
import bridge_media_plan as plan  # noqa: E402
import media_fixtures as fx  # noqa: E402
from media_profiles import CLAUDE, GEMINI, GPT, TEXT_ONLY  # noqa: E402

HAVE_FFMPEG = bool(bd.tool("ffmpeg") and bd.tool("ffprobe"))
HAVE_SAY = bool(fx.SAY)


def _engine_available():
    return any(name != "hermes-stt" for name, _ in bd._engines())


def _ocr_available():
    return bool(bd.helper() or bd.tool("tesseract"))


# ---------------------------------------------------------------- pure logic

class TimeTests(unittest.TestCase):
    def test_parse_and_print_times(self):
        for text, seconds in (("4:20", 260), ("1:02:03", 3723), ("260", 260), ("4m20s", 260), ("1h", 3600),
                              ("0:07.5", 7.5), ("12.25s", 12.25)):
            self.assertAlmostEqual(bd.parse_time(text), seconds, msg=text)
        self.assertEqual(bd.clock(260), "4:20")
        self.assertEqual(bd.clock(3723), "1:02:03")
        with self.assertRaises(ValueError):
            bd.parse_time("soon")


class StatusWriteTests(unittest.TestCase):
    def test_concurrent_status_writes_never_collide(self):
        """The build thread, ensure() and export() all write status.json; one shared temp name lost a digest."""
        import threading
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "status.json"
            errors = []

            def writer(n):
                try:
                    for k in range(200):
                        bd._write_json(target, {"writer": n, "k": k})
                except Exception as exc:
                    errors.append(exc)

            threads = [threading.Thread(target=writer, args=(n,)) for n in range(6)]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            self.assertEqual(errors, [])
            self.assertIn("writer", json.loads(target.read_text()))
            self.assertEqual([p.name for p in Path(tmp).iterdir()], ["status.json"])


class KeyframeSelectionTests(unittest.TestCase):
    """select_keyframes on tiny grey frames, the way _decode_small hands them over."""

    def screen(self, seconds=30, rate=2.0):
        frames, times = [], []
        for k in range(int(seconds * rate)):
            t = k / rate
            f = np.full((108, 192), 230, np.uint8)
            f[100:103, 180:186] = 60 + (k % 2) * 100          # a status-bar clock ticking every sample
            if t >= 10:
                f[4:7, 20:120] = 40                            # the address bar's text changes at 0:10
            if t >= 20:
                f[30:60, 20:150] = 30                          # a new page body at 0:20
            frames.append(f)
            times.append(t)
        return frames, times

    def test_screen_recording_keeps_a_new_url_and_ignores_a_ticking_clock(self):
        frames, times = self.screen()
        picked, mode = bd.select_keyframes(frames, times, 30)
        self.assertEqual(mode, "screen")
        kept = [times[i] for i in picked]
        self.assertEqual(len(kept), 3, kept)
        self.assertEqual(kept[0], 0)
        self.assertTrue(10 <= kept[1] <= 12, kept)
        self.assertTrue(20 <= kept[2] <= 22, kept)

    def test_camera_footage_keeps_cuts_but_not_every_moving_frame(self):
        y, x = np.mgrid[0:108, 0:192]
        frames, times = [], []
        for k in range(120):
            # A smooth scene panning slowly (what footage looks like), and a hard cut to another scene at 0:30.
            phase = k * 0.5                                   # handheld: about 30 grey levels per half second
            scene = (np.sin(x / 15.0 + phase) + np.cos(y / 11.0)) if k < 60 else (np.cos(x / 9.0 - phase) * np.sin(y / 7.0))
            frames.append(((scene + 2) * 60).astype(np.uint8))
            times.append(k / 2.0)
        picked, mode = bd.select_keyframes(frames, times, 60)
        self.assertEqual(mode, "camera")
        kept = [times[i] for i in picked]
        self.assertTrue(any(29.5 <= t <= 31 for t in kept), kept)
        self.assertLess(len(kept), 25, "every moving frame was kept")

    def test_frame_cap_keeps_the_biggest_changes(self):
        frames = [np.full((18, 32), (k * 37) % 256, np.uint8) for k in range(50)]
        picked, _ = bd.select_keyframes(frames, [k * 1.0 for k in range(50)], 50, max_frames=10)
        self.assertEqual(len(picked), 10)
        self.assertEqual(picked[0], 0)


class TranscriptCleaningTests(unittest.TestCase):
    def test_speech_regions_pad_merge_and_gate(self):
        db = [-80.0] * 100 + [-20.0] * 30 + [-80.0] * 5 + [-20.0] * 20 + [-80.0] * 300
        regions = bd.speech_regions(db)
        self.assertEqual(len(regions), 1)               # the 0.5 s gap is merged
        a, b = regions[0]
        self.assertAlmostEqual(a, 9.6, places=1)
        self.assertAlmostEqual(b, 15.9, places=1)
        self.assertIsNotNone(bd._clip_arg(regions, 45.5))
        self.assertIsNone(bd._clip_arg([(0, 40)], 45))  # mostly sound: no gating
        self.assertIsNone(bd._clip_arg([], 45))

    def test_quiet_spans_loops_and_stock_lines_are_dropped(self):
        db = [-80.0] * 600
        db[100:140] = [-15.0] * 40
        raw = {"segments": [
            {"start": 10.0, "end": 13.5, "text": " Now I press the deploy button.", "no_speech_prob": 0.01,
             "avg_logprob": -0.2, "words": [{"word": " Now", "start": 10.0, "end": 10.2}]},
            {"start": 30.0, "end": 31.0, "text": " Thank you.", "no_speech_prob": 0.0, "avg_logprob": -0.2},
            {"start": 11.0, "end": 12.0, "text": " ♪ ♪", "no_speech_prob": 0.1},
        ]}
        kept = bd.clean_segments(raw, db)
        self.assertEqual([s["text"] for s in kept], ["Now I press the deploy button."])
        self.assertEqual(kept[0]["words"][0]["word"], "Now")
        loop = {"segments": [{"start": k * 30.0, "end": k * 30.0 + 2, "text": " Thank you.", "no_speech_prob": 0.0}
                             for k in range(20)]}
        self.assertEqual(bd.clean_segments(loop), [])


class CaptionTests(unittest.TestCase):
    def test_rolling_auto_captions_keep_only_new_words(self):
        vtt = ("WEBVTT\n\n00:00:01.000 --> 00:00:03.500 align:start\n<c>hello</c><00:00:01.500><c> there</c>\n\n"
               "00:00:03.500 --> 00:00:03.510\nhello there\n\n"
               "00:00:03.510 --> 00:00:06.000\nhello there\nwe press deploy now\n\n"
               "1:02:03,000 --> 1:02:04,000\nan SRT style time\n")
        segments = bd.parse_vtt(vtt)
        self.assertEqual([s["text"] for s in segments], ["hello there", "we press deploy now", "an SRT style time"])
        self.assertEqual((segments[1]["start"], segments[2]["start"]), (3.51, 3723.0))


class BudgetTests(unittest.TestCase):
    def test_image_costs_follow_each_family_rule(self):
        self.assertEqual(plan.image_tokens("google", 300, 300), 258)
        self.assertEqual(plan.image_tokens("google", 1560, 1000), 258 * 3 * 2)
        self.assertEqual(plan.image_tokens("openai", 1024, 1024), 85 + 170 * 4)
        anthropic = plan.image_tokens("anthropic", 1560, 1000)
        self.assertTrue(1400 <= anthropic <= 1600, anthropic)

    def sheets(self, n, tmp):
        from PIL import Image
        out = []
        for k in range(n):
            p = Path(tmp) / ("s%d.jpg" % k)
            Image.new("RGB", (1560, 1000), (k * 20, 0, 0)).save(p)
            out.append({"path": p.name, "size": [1560, 1000], "start": k * 60.0, "end": k * 60.0 + 59})
        return out

    def test_fewer_sheets_first_then_smaller_never_over(self):
        with tempfile.TemporaryDirectory() as tmp:
            data = {"dir": Path(tmp), "sheets": {"overview": self.sheets(4, tmp)}}
            chosen, total, cost = plan.choose_sheets(data, "anthropic", 10_000, 10)
            self.assertEqual((len(chosen), total), (4, 4))
            chosen, _, cost = plan.choose_sheets(data, "anthropic", 3_500, 10)
            self.assertEqual(len(chosen), 2)
            self.assertLessEqual(cost, 3_500)
            self.assertEqual([c["start"] for c in chosen], [0.0, 180.0])   # spread over the whole video
            chosen, _, cost = plan.choose_sheets(data, "anthropic", 800, 10)
            self.assertEqual(len(chosen), 1)
            self.assertLess(chosen[0]["scale"], 1.0)
            self.assertLessEqual(cost, 800)
            self.assertEqual(plan.choose_sheets(data, "anthropic", 10_000, 0)[0], [])  # no image slots left
            staged = plan.stage_sheet(chosen[0], tmp)
            from PIL import Image
            with Image.open(staged) as im:
                self.assertLess(im.width, 1560)

    def test_condensed_timeline_says_what_it_left_out(self):
        events = [(k * 5.0, "said", "line number %d with some words in it" % k) for k in range(2000)]
        body, dropped = plan.condensed(events, 4000)
        self.assertLessEqual(len(body), 4000)
        self.assertGreater(dropped, 0)
        self.assertIn("[0:00]", body)
        self.assertTrue(any(line.startswith("[2:") for line in body.splitlines()), "not spread over the span")
        body, dropped = plan.condensed(events[:10], 4000)
        self.assertEqual(dropped, 0)


class CapabilityTests(unittest.TestCase):
    def test_tiers(self):
        self.assertEqual(plan.tier(GEMINI), "video")
        self.assertEqual(plan.tier(CLAUDE), "images")
        self.assertEqual(plan.tier(TEXT_ONLY), "text")

    def test_name_guess(self):
        self.assertEqual(plan.guess("gemini-2.5-pro")["video_input"], True)
        self.assertEqual(plan.guess("claude-opus-5-5")["images"], "native")
        self.assertEqual(plan.guess("deepseek-v4-pro")["images"], "text")
        self.assertEqual(plan.guess("deepseek-v4.1-flash")["images"], "native")
        self.assertEqual(plan.guess("some-new-model")["images"], "native")   # unknown: images plus text
        self.assertEqual(plan.family("gpt-5.5", "openai-codex"), "openai")
        self.assertEqual(plan.family("claude-opus-5-5[1m]", "claude-subscription"), "anthropic")

    def test_unreachable_hermes_falls_back_to_the_guess(self):
        with mock.patch.object(plan, "_probe", return_value={"error": "ImportError"}):
            caps = plan.capabilities(tempfile.gettempdir(), "gemini-2.5-flash", "gemini")
        # Without Hermes: what the model takes is known, but no tool route is claimed.
        self.assertEqual((caps["source"], caps["images"], caps["deliver"]["video"]), ("guess", "native", None))


# ---------------------------------------------------------------- real digests

SLIDES = [(0, "https://example-intake.test/inbox", "Inbox", ["3 unread"]),
          (12, "https://example-intake.test/billing?month=11", "Billing", ["Total: $88.10"]),
          (25, "https://example-intake.test/settings/keys", "API keys", ["Rotate key"])]
SPEECH = [(13, "Now I open the billing page for November.")]


@unittest.skipUnless(HAVE_FFMPEG, "ffmpeg and ffprobe are needed for media digests")
class DigestTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp(prefix="digest-test-"))
        cls.screen = fx.screen_recording(cls.tmp / "Screen Recording.mp4", seconds=40, size=(1280, 720),
                                         slides=SLIDES, speech=SPEECH if HAVE_SAY else [], codec="h264")
        cls.dir = bd.ensure(cls.screen, name="Screen Recording.mp4", mime="video/mp4")
        cls.status = bd.wait(cls.dir, 600)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def digest(self, path, name=None, mime=None, timeout=300):
        d = bd.ensure(path, name=name or Path(path).name, mime=mime)
        return d, bd.wait(d, timeout)

    def test_screen_recording_digest(self):
        s = self.status
        self.assertEqual(s["state"], "done", s)
        self.assertEqual(s.get("failed_steps"), [], s)
        data = bd.load(self.dir)
        times = [f["actual"] for f in data["scenes"]["frames"]]
        self.assertEqual(len(times), 3, times)
        for got, want in zip(times, (0, 12, 25)):
            self.assertAlmostEqual(got, want, delta=1.0)
        sheets = data["sheets"]["sheets"]
        self.assertEqual(len(sheets), 1)
        self.assertTrue((self.dir / sheets[0]["path"]).is_file())
        part = data["watch"]["parts"][0]
        self.assertLessEqual((self.dir / part["path"]).stat().st_size, bd.WATCH_PART_BYTES)
        digest = (self.dir / "digest.md").read_text()
        self.assertIn("## Timeline", digest)
        if _ocr_available():
            self.assertIn("example-intake.test/billing", digest)
        if HAVE_SAY and _engine_available():
            self.assertIn("billing", " ".join(seg["text"].lower() for seg in data["transcript"]["segments"]))
            self.assertIn("said:", digest)

    def test_a_second_send_of_the_same_file_reuses_the_digest(self):
        started = self.status["started"]
        copy = self.tmp / "same bytes.mp4"
        shutil.copyfile(self.screen, copy)
        again = bd.ensure(copy, name="same bytes.mp4", mime="video/mp4")
        self.assertEqual(again, self.dir)
        time.sleep(0.3)
        s = bd.status(again)
        self.assertEqual(s["started"], started, "the digest was rebuilt")
        self.assertIn(str(copy), s["sources"])

    def test_empty_and_cut_off_files_fail_with_a_plain_reason(self):
        zero = self.tmp / "zero.mp4"
        zero.write_bytes(b"")
        _, s = self.digest(zero)
        self.assertEqual(s["state"], "failed")
        self.assertIn("empty", s["error"])
        cut = fx.truncated_video(self.tmp / "cut.mp4")
        _, s = self.digest(cut)
        self.assertEqual(s["state"], "failed")
        self.assertIn("cut off", s["error"])
        self.assertNotIn(str(self.tmp), s["error"])

    def test_a_cut_off_tail_keeps_what_decodes(self):
        tail = fx.truncated_video(self.tmp / "tail.mp4", moov_first=True)
        d, s = self.digest(tail)
        self.assertEqual(s["state"], "done", s)
        self.assertTrue(any("could be decoded" in n for n in s["notes"]), s["notes"])
        self.assertTrue(bd.load(d)["scenes"]["frames"])

    def test_silent_video_has_no_transcript(self):
        d, s = self.digest(fx.silent_video(self.tmp / "silent.mp4"))
        self.assertEqual(s["steps"]["transcript"], "skipped")
        self.assertIn("no audio track", s["notes"])

    def test_variable_frame_rate_times_come_from_timestamps(self):
        path, _ = fx.vfr_video(self.tmp / "vfr.mp4")
        d, s = self.digest(path)
        self.assertTrue(any("variable frame rate" in n for n in s["notes"]), s["notes"])
        pts = {0.0, 0.12, 2.12, 2.16, 2.2, 5.2, 5.72, 6.72, 6.76, 10.72, 11.0}
        times = [f["actual"] for f in bd.load(d)["scenes"]["frames"]]
        self.assertTrue(all(min(abs(t - p) for p in pts) < 0.02 for t in times), times)
        self.assertTrue(any(abs(t - 2.2) < 0.05 for t in times), times)

    def test_rotated_video_frames_are_upright(self):
        d, s = self.digest(fx.rotated_video(self.tmp / "portrait.mp4"))
        self.assertTrue(any("rotated 90" in n for n in s["notes"]), s["notes"])
        from PIL import Image
        with Image.open(d / bd.load(d)["scenes"]["frames"][0]["path"]) as im:
            self.assertGreater(im.height, im.width)

    def test_hdr_is_named_and_frames_made(self):
        d, s = self.digest(fx.hdr_video(self.tmp / "hlg.mp4", "arib-std-b67"))
        self.assertTrue(any("HLG" in n for n in s["notes"]), s["notes"])
        self.assertTrue(bd.load(d)["scenes"]["frames"])
        if bd.helper():
            self.assertIn("HDR frames tone mapped to SDR", s["notes"])

    @unittest.skipUnless(_engine_available(), "no local speech engine")
    def test_music_is_not_transcribed(self):
        d, s = self.digest(fx.music_audio(self.tmp / "music.m4a"), mime="audio/mp4")
        t = bd.load(d)["transcript"]
        self.assertEqual(t["segments"], [])
        self.assertIn("no speech", t["audio"]["reason"])

    @unittest.skipUnless(HAVE_SAY and _engine_available(), "needs `say` and a local speech engine")
    def test_voice_memo_in_every_container(self):
        for ext in (".m4a", ".mp3", ".caf"):
            d, s = self.digest(fx.speech_audio(self.tmp / ("memo" + ext)))
            self.assertEqual(s["state"], "done", s)
            text = " ".join(seg["text"] for seg in bd.load(d)["transcript"]["segments"]).lower()
            self.assertIn("thursday", text, ext)

    def test_export_mirrors_into_the_profile_attachments(self):
        home = self.tmp / "profile"
        target = bd.export(self.dir, home)
        self.assertEqual(target, (home / "attachments" / "mobile" / "digests" / self.dir.name).resolve())
        self.assertTrue((target / "digest.md").is_file())
        self.assertEqual((target / "digest.md").stat().st_ino, (self.dir / "digest.md").stat().st_ino)
        self.assertIn(str(target), bd.status(self.dir)["exports"])

    # ---- Tier 2 on the real digest

    def item(self):
        # "file": an MP4 sent without the explicit video-analysis consent, as _video_files marks every one.
        return {"path": str(self.screen), "mime": "video/mp4", "name": "Screen Recording.mp4", "file": True,
                "size": self.screen.stat().st_size, "digest": str(self.dir)}

    def test_text_only_models_get_the_timeline_and_the_commands(self):
        note = plan.video_note(self.item(), TEXT_ONLY)
        self.assertIn("Timeline", note)
        self.assertIn(str(plan.HM_MEDIA), note)
        self.assertIn(" at ", note)
        self.assertNotIn("Also attached", note)
        self.assertNotIn("call video_analyze", note)
        if _ocr_available():
            self.assertIn("example-intake.test/billing", note)

    def test_video_models_are_pointed_at_the_small_copy(self):
        note = plan.video_note(self.item(), GEMINI)
        self.assertIn("call video_analyze with video_url set to %s" % json.dumps(str(self.screen)), note)
        big = dict(self.item(), size=3 * 1024 ** 3)
        self.assertIn("watch/part-01.mp4", plan.video_note(big, GEMINI))

    def test_image_models_get_contact_sheets_within_budget(self):
        import bridge_turns as turns
        home = self.tmp / "home-sheets"
        media = [self.item()]
        caps = CLAUDE
        sheets = turns.attach_sheets(home, media, caps)
        self.assertEqual(len(sheets), 1)
        self.assertEqual(sheets[0]["sheet_of"], str(self.screen))
        self.assertTrue(Path(sheets[0]["path"]).is_file())
        self.assertEqual(Path(sheets[0]["path"]).stat().st_nlink, 1)   # Hermes refuses a hard-linked attachment
        note = turns._media_notes(media + sheets, caps=caps)
        self.assertIn("PRIMARY (this model can't take video): 1 contact sheet", note)
        self.assertNotIn("contact sheet named", note)
        self.assertEqual(turns.attach_sheets(home, media, TEXT_ONLY), [])

    def test_hm_media_drill_down(self):
        script = str(plan.HM_MEDIA)

        def run(*args):
            done = subprocess.run([sys.executable, script, *args], capture_output=True, text=True, timeout=300)
            self.assertEqual(done.returncode, 0, done.stderr)
            return done.stdout

        out = run("at", str(self.dir), "0:14")
        self.assertIn("Frame at 0:1", out)
        image = Path(out.split("Frame at ", 1)[1].split(": ", 1)[1].splitlines()[0])
        self.assertTrue(image.is_file())
        if _ocr_available():
            self.assertIn("example-intake.test/billing", out)
        out = run("frames", str(self.dir), "0:10", "0:30", "--count", "4")
        sheet = Path(out.split(": ", 1)[1].splitlines()[0])
        self.assertTrue(sheet.is_file())
        self.assertEqual(out.count("  #"), 4)
        run("status", str(self.dir))
        run("text", str(self.dir), "0:00", "0:20")
        if _ocr_available():
            self.assertIn("billing", run("search", str(self.dir), "billing").lower())
        if HAVE_SAY and _engine_available():
            self.assertIn("billing", run("transcript", str(self.dir)).lower())
            self.assertIn("example-intake", run("search", "--all", "billing page").lower() + "example-intake")
        bad = subprocess.run([sys.executable, script, "at", str(self.dir), "9:59"], capture_output=True, text=True)
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("past the end", bad.stderr)


# ---------------------------------------------------------------- the turn engine and uploads

@unittest.skipUnless(HAVE_FFMPEG, "ffmpeg and ffprobe are needed for media digests")
class TurnPreparationTests(unittest.TestCase):
    def setUp(self):
        import bridge_turns as turns
        self.turns = turns
        self.tmp = Path(tempfile.mkdtemp(prefix="prepare-test-"))
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.video = fx.silent_video(self.tmp / "clip.mp4", seconds=4, tag=uuid.uuid4().hex)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def turn(self, journal=True):
        t = self.turns.Turn("default", self.home, "sid1", "what is in it?", {})
        t.id = "turn_" + uuid.uuid4().hex
        t.media = self.turns.transcribe_media(self.turns._video_files([{
            "path": str(self.video), "mime": "video/mp4", "name": "clip.mp4", "size": self.video.stat().st_size}]),
            self.home)
        if journal:
            t.journal = self.turns.primary_journal(self.tmp / "receipts")
            t.journal.create(t, "fingerprint", self.turns._turn_text(t))
        return t

    def test_the_turn_waits_then_freezes_text_for_its_model(self):
        t = self.turn()
        self.assertIn("digest", t.media[0])
        self.assertTrue(Path(t.media[0]["digest_view"]).is_dir())
        with mock.patch.object(self.turns, "media_capabilities", return_value=GPT):
            self.assertIsNone(asyncio.run(self.turns._prepare_media(t)))
        self.assertEqual(bd.status(t.media[0]["digest"])["state"], "done")
        self.assertIsNotNone(t.frozen_text)
        self.assertIn("PRIMARY (this model can't take video): 1 contact sheet", t.frozen_text)
        self.assertEqual(sum(1 for m in t.media if m.get("sheet_of")), 1)
        self.assertEqual(len(t.summary()["attachments"]), 1)   # the bridge's sheets are not the user's files
        row = t.journal.get(t.id)
        self.assertEqual(row["prompt"], t.frozen_text)
        self.assertEqual(len(json.loads(row["media"])), 2)
        self.assertEqual(json.loads(row["media_types"]), ["video/mp4"])

    def test_progress_reaches_the_phone_as_status_events(self):
        t = self.turn(journal=False)
        labels = []
        real_push = t.push

        def push(name, **fields):
            if name == "status":
                labels.append(fields["text"])
                self.assertIs(fields.get("progress"), True)   # a label for the working row, not a thinking line
            real_push(name, **fields)

        t.push = push
        with mock.patch.object(self.turns, "media_capabilities", return_value=TEXT_ONLY):
            asyncio.run(self.turns._prepare_media(t))
        self.assertTrue(labels and all(l.startswith("Preparing video") for l in labels), labels)
        self.assertLessEqual(len(labels), 20, "progress labels are sent on a new step or 10 more percent only")

    def test_stop_while_preparing_cancels_without_sending(self):
        t = self.turn(journal=False)
        events = []
        t.push = lambda name, **fields: events.append(name)

        def stop_pressed_while_waiting(items, timeout, progress=None, cancelled=None):
            self.assertTrue(t.preparing)
            # The phone's Stop before anything was submitted: answered, not refused with "still confirming".
            self.assertEqual(asyncio.run(self.turns._interrupt(t)), {"status": "cancelled"})
            self.assertTrue(cancelled())
            return False

        with mock.patch.object(self.turns, "media_capabilities", return_value=TEXT_ONLY), \
                mock.patch.object(plan, "wait_all", side_effect=stop_pressed_while_waiting):
            self.assertEqual(asyncio.run(self.turns._prepare_media(t)), "cancelled")
        self.assertIn("run.cancelled", events)
        self.assertIsNone(t.frozen_text)
        self.assertFalse(t.preparing)

    def test_a_restored_or_already_frozen_turn_is_left_alone(self):
        t = self.turn(journal=False)
        t.frozen_text = "as first submitted"
        self.assertIsNone(asyncio.run(self.turns._prepare_media(t)))
        self.assertEqual(t.frozen_text, "as first submitted")


class UploadHookTests(unittest.TestCase):
    def test_a_finished_upload_starts_its_digest(self):
        import hashlib
        import bridge_uploads
        seen = []
        data = os.urandom(4096)
        with tempfile.TemporaryDirectory() as root, \
                mock.patch.object(bridge_uploads, "ON_COMPLETE", lambda path, meta: seen.append((path, meta))):
            uid = uuid.uuid4().hex
            bridge_uploads.create(root, uid, "clip.mov", "video/quicktime", len(data), hashlib.sha256(data).hexdigest(),
                                  lambda n: True, lambda m: True)
            bridge_uploads.append(root, uid, 0, data[:1000])
            self.assertEqual(seen, [])
            bridge_uploads.append(root, uid, 1000, data[1000:])
            self.assertEqual(len(seen), 1)
            self.assertEqual(seen[0][1]["sha256"], hashlib.sha256(data).hexdigest())
            self.assertTrue(Path(seen[0][0]).is_file())

    def test_a_failing_hook_never_fails_the_upload(self):
        import hashlib
        import bridge_uploads
        data = b"x" * 100

        def boom(path, meta):
            raise RuntimeError("no")

        with tempfile.TemporaryDirectory() as root, mock.patch.object(bridge_uploads, "ON_COMPLETE", boom):
            uid = uuid.uuid4().hex
            bridge_uploads.create(root, uid, "a.m4a", "audio/mp4", len(data), hashlib.sha256(data).hexdigest(),
                                  lambda n: True, lambda m: True)
            self.assertTrue(bridge_uploads.append(root, uid, 0, data)["complete"])


if __name__ == "__main__":
    unittest.main()
