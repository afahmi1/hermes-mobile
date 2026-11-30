"""NATIVE FIRST, per capability profile: what each model is sent natively and what only as digest.

Gemini gets the real video (through video_analyze on the original, or attached once Hermes admits video). Claude,
GPT and DeepSeek V4.1 Flash get real images and PDF pages (the PDF itself once Hermes admits PDFs), and contact
sheets for video. A text-only model gets the digest: transcript, screen text and scene captions. The digest is
backup context whenever the original goes natively. Real digests of synthesized files, real staging and notes;
the model call and Hermes's own vision tool are stubbed, and no Hermes session is ever started."""
import _isolation  # noqa: F401
import asyncio
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "Bridge"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import bridge_digest as bd  # noqa: E402
import bridge_media  # noqa: E402
import bridge_media_plan as plan  # noqa: E402
import bridge_turns as turns  # noqa: E402
import media_fixtures as fx  # noqa: E402
from media_profiles import (CLAUDE, CLAUDE_FUTURE, DEEPSEEK_FLASH, GEMINI, GEMINI_FUTURE, GPT, IMAGE_MODELS,  # noqa: E402
                            TEXT_ONLY)

HAVE_FFMPEG = bool(bd.tool("ffmpeg") and bd.tool("ffprobe"))
FILEWORKS = bd.fileworks()


class CapabilityTableTests(unittest.TestCase):
    """build() from what Hermes reports: what the model takes, and how this Hermes can deliver each type."""

    def test_routes_per_model(self):
        self.assertEqual(GEMINI["deliver"], {"image": "attach", "video": "tool", "audio": "video_tool", "pdf": "pages"})
        for name, caps in IMAGE_MODELS.items():
            with self.subTest(name):
                self.assertEqual(caps["deliver"]["image"], "attach")
                self.assertIsNone(caps["deliver"]["video"])
                self.assertEqual(caps["deliver"]["pdf"], "pages")
        self.assertEqual(TEXT_ONLY["deliver"], {"image": None, "video": None, "audio": None, "pdf": None})

    def test_a_hermes_that_admits_pdf_audio_and_video_gets_the_originals(self):
        self.assertEqual(GEMINI_FUTURE["deliver"], {"image": "attach", "video": "attach", "audio": "attach", "pdf": "attach"})
        self.assertEqual(CLAUDE_FUTURE["deliver"]["pdf"], "attach")
        self.assertIsNone(CLAUDE_FUTURE["deliver"]["video"])          # Claude takes no video, whatever Hermes admits

    def test_video_tool_routes(self):
        explicit_no_video = plan.build({"source": "hermes", "model": "gemini-2.5-flash", "provider": "gemini",
                                        "modalities": ["text", "image", "video"], "hermes_mimes": ["image/png"],
                                        "video_tool": False})
        self.assertIsNone(explicit_no_video["deliver"]["video"])      # tool off, or its model can't take video
        aux_gemini = plan.build({"source": "hermes", "model": "claude-opus-5-5", "provider": "anthropic",
                                 "modalities": ["text", "image"], "hermes_mimes": ["image/png"], "video_tool": True})
        self.assertIsNone(aux_gemini["deliver"]["video"])             # the turn's model must take video itself

    def test_catalog_gaps_use_the_override_table(self):
        flash = plan.build({"source": "hermes", "model": "deepseek/deepseek-v4.1-flash", "provider": "openrouter",
                            "modalities": None, "hermes_mimes": ["image/png"]})
        self.assertEqual(flash["takes"], ["image"])
        claude_route = plan.build({"source": "hermes", "model": "claude-opus-5-5[1m]", "provider": "claude-subscription",
                                   "modalities": ["image"], "hermes_mimes": ["image/png"]})
        self.assertIn("pdf", claude_route["takes"])                   # the route's catalog entry lags the model
        self.assertEqual(plan.guess("deepseek-v4-pro")["takes"], [])

    def test_an_unknown_model_is_images_plus_text(self):
        unknown = plan.build({"source": "hermes", "model": "brand-new-7b", "provider": "somewhere", "modalities": None,
                              "images": "text", "hermes_mimes": ["image/png", "image/jpeg"]})
        self.assertEqual(unknown["takes"], ["image"])
        self.assertEqual(unknown["deliver"]["image"], "attach")
        self.assertEqual(plan.guess("brand-new-7b")["deliver"]["image"], "attach")

    def test_capabilities_reads_hermes_through_the_probe(self):
        reported = {"source": "hermes", "model": "deepseek-v4.1-flash", "provider": "deepseek",
                    "modalities": ["text", "image"], "hermes_mimes": ["image/jpeg", "image/png"], "video_tool": "follows-model"}
        with mock.patch.object(plan, "_probe", return_value=reported):
            caps = plan.capabilities(tempfile.gettempdir(), "deepseek-v4.1-flash", "deepseek")
        self.assertEqual((caps["source"], caps["deliver"]["image"], caps["deliver"]["video"]), ("hermes", "attach", None))
        with mock.patch.object(plan, "_probe", return_value={"error": "ImportError"}):
            caps = plan.capabilities(tempfile.gettempdir(), "gemini-2.5-flash", "gemini")
        self.assertEqual(caps["source"], "guess")
        self.assertIn("video", caps["takes"])


@unittest.skipUnless(HAVE_FFMPEG, "ffmpeg is needed for media digests")
class NativeFirstTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp(prefix="native-first-"))
        cls.home = cls.tmp / "home"
        cls.home.mkdir()
        tag = uuid.uuid4().hex
        cls.video = fx.screen_recording(cls.tmp / "Recording.mp4", seconds=20, size=(1280, 720), codec="h264",
                                        slides=[(0, "https://a.example/one", "One", ["first"]),
                                                (10, "https://a.example/two", "Two", ["second %s" % tag[:6]])],
                                        speech=[(11, "Here is the second page.")] if fx.SAY else [])
        cls.audio = fx.speech_audio(cls.tmp / "memo.m4a") or fx.music_audio(cls.tmp / "memo.m4a")
        cls.files = {}
        if FILEWORKS:
            done = subprocess.run([FILEWORKS, str(Path(__file__).with_name("file_fixtures.py")), str(cls.tmp / "files")],
                                  capture_output=True, text=True, timeout=900)
            cls.files = json.loads(done.stdout.strip().splitlines()[-1])["made"]
        cls.items = {}
        for name, path, mime in (("video", cls.video, "video/mp4"), ("audio", cls.audio, "audio/mp4"),
                                 ("pdf", cls.files.get("report.pdf"), "application/pdf"),
                                 ("deck", cls.files.get("deck.pptx"),
                                  "application/vnd.openxmlformats-officedocument.presentationml.presentation"),
                                 ("photo", cls.files.get("photo.jpg"), "image/jpeg")):
            if not path:
                continue
            path = Path(path)
            item = {"path": str(path), "name": path.name, "mime": mime, "size": path.stat().st_size, "file": True}
            turns.transcribe_media([item], cls.home)
            cls.items[name] = item
        for item in cls.items.values():
            bd.wait(item["digest"], 600)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def plan(self, name, caps, **changes):
        item = dict(self.items[name], **changes)
        return item, plan.plan_attachments([item], caps)

    def note(self, name, caps, **changes):
        item = dict(self.items[name], **changes)
        staged = turns.attach_sheets(self.home, [item], caps)
        return turns._media_notes([item] + staged, caps=caps), staged

    # ---- video

    def test_gemini_watches_the_real_video(self):
        item, entries = self.plan("video", GEMINI)
        self.assertFalse([e for e in entries if e["what"] == "original"])     # this Hermes can't attach video...
        self.assertTrue(all(e["role"] == "backup" for e in entries))          # ...so the sheets are only backup
        note, _ = self.note("video", GEMINI)
        self.assertIn("PRIMARY: watch the original first: call video_analyze with video_url set to %s"
                      % json.dumps(item["path"]), note)
        self.assertIn("BACKUP", note)
        self.assertLess(note.index("PRIMARY"), note.index("BACKUP"))

    def test_gemini_gets_the_video_attached_once_hermes_admits_video(self):
        item, entries = self.plan("video", GEMINI_FUTURE)
        self.assertEqual(entries[0], {"source": item["path"], "mime": "video/mp4", "label": "the video itself",
                                      "for": item["path"], "role": "primary", "what": "original"})
        note, staged = self.note("video", GEMINI_FUTURE)
        self.assertIn("PRIMARY: the video itself is attached, the original at full quality", note)
        original = next(m for m in staged if m["what"] == "original")
        self.assertEqual(Path(original["path"]).read_bytes(), Path(item["path"]).read_bytes())   # bit for bit
        self.assertTrue(turns._sent_natively(original))

    def test_a_video_over_the_tool_limit_says_why_it_gets_the_copy(self):
        note, _ = self.note("video", GEMINI, size=2 * 1024 ** 3)
        self.assertIn("over video_analyze's 50 MB limit", note)
        self.assertIn("watch/part-01.mp4", note)

    def test_image_models_get_contact_sheets_as_the_primary_input(self):
        for name, caps in IMAGE_MODELS.items():
            with self.subTest(name):
                _item, entries = self.plan("video", caps)
                self.assertTrue(entries and all(e["what"] == "sheet" and e["role"] == "primary" for e in entries))
                note, staged = self.note("video", caps)
                self.assertIn("PRIMARY (this model can't take video)", note)
                self.assertNotIn("call video_analyze", note)
                for m in staged:
                    self.assertEqual(Path(m["path"]).read_bytes()[:3], b"\xff\xd8\xff")   # JPEG, not the PNG bug
                    self.assertTrue(turns._sent_natively(m))

    def test_a_text_only_model_gets_transcript_screen_text_and_scene_captions(self):
        _item, entries = self.plan("video", TEXT_ONLY)
        self.assertEqual(entries, [])
        t = turns.Turn("default", self.home, "sid-text", "what happens?", {})
        t.id = "turn_" + uuid.uuid4().hex
        t.media = [dict(self.items["video"])]
        captions = {str(Path(self.items["video"]["digest"]) / "sheets" / "sheet-001.jpg"):
                    "#1: a browser on page One\n#2: a browser on page Two, a cursor on the address bar"}
        with mock.patch.object(turns, "media_capabilities", return_value=TEXT_ONLY), \
                mock.patch.object(plan, "_caption_sheets", return_value=captions) as asked, \
                mock.patch.object(plan, "ensure_captions", wraps=plan.ensure_captions):
            (Path(self.items["video"]["digest"]) / "captions.json").unlink(missing_ok=True)
            asyncio.run(turns._prepare_media(t))
        self.assertTrue(asked.called)                                   # the profile's vision model, once
        text = t.frozen_text
        self.assertIn("PRIMARY (this model can't see video or pictures)", text)
        self.assertIn("scene: frame 2: a browser on page Two", text)
        self.assertIn("a.example/two", text)                            # screen text
        self.assertFalse([m for m in t.media if m.get("sheet_of")])     # nothing attached for a text model

    # ---- PDFs and documents

    @unittest.skipUnless(FILEWORKS, "fileworks is not installed")
    def test_image_models_get_the_pdf_pages_as_the_primary_input(self):
        for name, caps in list(IMAGE_MODELS.items()) + [("gemini", GEMINI)]:
            with self.subTest(name):
                _item, entries = self.plan("pdf", caps)
                self.assertEqual([e["what"] for e in entries], ["page"])
                self.assertEqual(entries[0]["role"], "primary")
                note, _ = self.note("pdf", caps)
                self.assertIn("PRIMARY: its pages are attached as images at full size (page 1)", note)
                self.assertIn("Its text, as backup", note)

    @unittest.skipUnless(FILEWORKS, "fileworks is not installed")
    def test_the_pdf_itself_once_hermes_admits_pdfs(self):
        item, entries = self.plan("pdf", CLAUDE_FUTURE)
        self.assertEqual([(e["what"], e["source"], e["mime"]) for e in entries],
                         [("original", item["path"], "application/pdf")])
        note, _ = self.note("pdf", CLAUDE_FUTURE)
        self.assertIn("PRIMARY: the PDF itself is attached, at full quality", note)

    @unittest.skipUnless(FILEWORKS, "fileworks is not installed")
    def test_a_deck_goes_as_its_slides_or_as_its_pdf(self):
        if not bd.file_facts(self.items["deck"]["digest"]).get("converted_pdf"):
            self.skipTest("no LibreOffice")
        _item, entries = self.plan("deck", GPT)
        self.assertEqual([e["label"] for e in entries], ["slide 1", "slide 2", "slide 3"])
        _item, entries = self.plan("deck", CLAUDE_FUTURE)
        self.assertEqual([(e["what"], Path(e["source"]).name) for e in entries], [("original", "converted.pdf")])

    @unittest.skipUnless(FILEWORKS, "fileworks is not installed")
    def test_a_text_only_model_reads_the_pdf_as_text(self):
        _item, entries = self.plan("pdf", TEXT_ONLY)
        self.assertEqual(entries, [])
        note, _ = self.note("pdf", TEXT_ONLY)
        self.assertIn("PRIMARY, its content", note)
        self.assertIn("Quarterly report", note)

    # ---- audio

    def test_gemini_hears_the_audio_itself(self):
        note, _ = self.note("audio", GEMINI)
        self.assertIn("PRIMARY: listen to it first: call video_analyze", note)
        self.assertIn("listen-01.mp4", note)
        listen = Path(self.items["audio"]["digest"]) / "watch" / "listen-01.mp4"
        facts = bd.probe(listen)
        self.assertTrue(facts["audio"] and facts["video"])           # the original sound under a still picture
        note, staged = self.note("audio", GEMINI_FUTURE)
        self.assertIn("PRIMARY: the audio file itself is attached", note)
        self.assertEqual([m["what"] for m in staged], ["original"])

    def test_models_without_audio_get_the_transcript(self):
        for caps in (CLAUDE, DEEPSEEK_FLASH, TEXT_ONLY):
            note, staged = self.note("audio", caps)
            self.assertEqual(staged, [])
            self.assertNotIn("PRIMARY: listen", note)
            if fx.SAY and bd.status(self.items["audio"]["digest"]).get("steps", {}).get("transcript") == "done":
                self.assertIn("[User sent audio:", note)                 # Hermes's own voice-note format

    # ---- photos

    @unittest.skipUnless(FILEWORKS, "fileworks is not installed")
    def test_photos_go_as_themselves_and_the_digest_is_only_extra(self):
        raw = Path(self.items["photo"]["path"]).read_bytes()
        for caps in (CLAUDE, GPT, DEEPSEEK_FLASH, GEMINI, TEXT_ONLY):
            frames = bridge_media.decode([{"filename": "photo.jpg", "mime": "image/jpeg",
                                           "base64": __import__("base64").b64encode(raw).decode()}], clips=False)
            staged = turns.transcribe_media(bridge_media.stage(frames, self.home), self.home)
            bd.wait(staged[0]["digest"], 120)
            native = [m for m in staged if turns._sent_natively(m)]
            self.assertEqual(len(native), 1)                            # the photo itself, untouched
            self.assertEqual(Path(native[0]["path"]).read_bytes(), raw)
            self.assertEqual(turns.attach_sheets(self.home, staged, caps), [])
            note = turns._media_notes(staged, caps=caps)
            self.assertIn("About the photos", note)                     # EXIF and GPS, as extra context
            self.assertIn("37.77490", note)


if __name__ == "__main__":
    unittest.main()
