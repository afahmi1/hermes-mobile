"""Every format an iPhone writes, from a real sample in Tests/fixtures/iphone, goes through the bridge's real intake
(decode, stage, transcribe/probe, note) and the agent is told something useful: what it is, where it is, and how to
read it. Speech-to-text is replaced with a stub (it needs keys and a network); everything else is the real code."""
import base64
import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import _isolation  # noqa: F401
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_media
import bridge_turns as turns

FIXTURES = Path(__file__).resolve().parent / "fixtures" / "iphone"

# (extension, MIME the phone sends (MediaFormats.iPhone), words the note must contain)
FORMATS = [
    ("heic", "image/heic", ["original file, untouched", "JPEG copy"]),
    ("heif", "image/heif", ["original file, untouched", "JPEG copy"]),
    ("heics", "image/heic-sequence", ["burst", "3 frames", "first frame"]),
    ("jpeg", "image/jpeg", None),            # native: the model sees it, no note needed
    ("png", "image/png", ["JPEG copy"]),
    ("tiff", "image/tiff", ["JPEG copy"]),
    ("gif", "image/gif", ["JPEG copy"]),
    ("webp", "image/webp", ["JPEG copy"]),
    ("avif", "image/avif", ["JPEG copy"]),
    ("jxl", "image/jxl", ["image"]),
    ("dng", "image/x-adobe-dng", ["image"]),
    ("mov", "video/quicktime", ["video", "64x48", "hevc", "audio: aac", "video_analyze"]),
    ("mp4", "video/mp4", ["video", "h264", "video_analyze"]),
    ("m4v", "video/x-m4v", ["video", "h264"]),
    ("m4a", "audio/x-m4a", ["User sent audio"]),
    ("caf", "audio/x-caf", ["User sent audio"]),
    ("aiff", "audio/aiff", ["User sent audio"]),
    ("wav", "audio/vnd.wave", ["User sent audio"]),
    ("mp3", "audio/mpeg", ["User sent audio"]),
    ("flac", "audio/flac", ["User sent audio"]),
    ("pdf", "application/pdf", ["read_file", "scan", "pdftoppm"]),
]


def _fake_transcribe(media, home, timeout=180):
    """The real probe pass, with speech-to-text stubbed."""
    for item in media:
        if str(item.get("mime") or "").startswith("video/") and "probe" not in item:
            item["probe"] = turns._probe(item["path"]) or {}
        if turns._is_audio(item):
            item["transcript"] = "hello from the phone"
    return media


@unittest.skipUnless(shutil.which("ffprobe") or turns._ffprobe(), "ffprobe is needed for the video notes")
class IPhoneFormatIntakeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def intake(self, name, mime):
        raw = (FIXTURES / name).read_bytes()
        frames = bridge_media.decode([{"filename": "IMG_0001" + Path(name).suffix, "mime": mime,
                                       "base64": base64.b64encode(raw).decode()}], clips=False)
        staged = _fake_transcribe(turns._video_files(bridge_media.stage(frames, self.home)), self.home)
        return staged, turns._media_notes(staged)

    def test_every_iphone_format_is_accepted_and_described(self):
        self.assertEqual({f[0] for f in FORMATS} | {"jpg"}, {
            "heic", "heif", "heics", "jpeg", "jpg", "png", "tiff", "gif", "webp", "avif", "jxl", "dng", "mov", "mp4",
            "m4v", "m4a", "caf", "aiff", "wav", "mp3", "flac", "pdf"}, "fixture list drifted from MediaFormats.iPhone")
        for ext, mime, words in FORMATS:
            with self.subTest(ext=ext):
                staged, note = self.intake("sample." + ext, mime)
                originals = [m for m in staged if not m.get("copy_of")]
                self.assertEqual(len(originals), 1, "one attachment, not split")
                original = originals[0]
                self.assertEqual(Path(original["path"]).read_bytes(), (FIXTURES / ("sample." + ext)).read_bytes(),
                                 "the original is staged byte for byte")
                if words is None:
                    self.assertTrue(original["mime"] == "image/jpeg")
                    continue
                self.assertIn(json.dumps(original["path"])[1:-1], note, "the note gives the path")
                for w in words:
                    self.assertIn(w.lower(), note.lower(), "%s note lacks %r: %s" % (ext, w, note))

    def test_spatial_style_video_names_its_extra_track(self):
        staged, note = self.intake("sample-spatial.mov", "video/quicktime")
        self.assertIn("video track 2", note)
        self.assertIn("Right eye", note)
        tracks = staged[0]["probe"]["tracks"]
        self.assertEqual([t["type"] for t in tracks], ["video", "video", "audio"])

    def test_extra_track_words_cover_stereo_and_cinematic_metadata(self):
        tracks = [turns._track({"codec_type": "video", "codec_name": "hevc", "width": 1920, "height": 1080,
                                "side_data_list": [{"side_data_type": "Stereo 3D"}]}),
                  turns._track({"codec_type": "data", "codec_tag_string": "mebx",
                                "tags": {"handler_name": "Core Media Metadata"}}),
                  turns._track({"codec_type": "data", "codec_tag_string": "mebx"})]
        words = " ".join(turns._extra_tracks(tracks))
        self.assertIn("spatial video", words)
        self.assertIn("2 timed metadata tracks", words)
        self.assertIn("Cinematic", words)
        self.assertEqual(turns._extra_tracks([turns._track({"codec_type": "video", "codec_name": "h264"}),
                                              turns._track({"codec_type": "audio", "codec_name": "aac"})]), [],
                         "an ordinary video has nothing extra")

    def test_portrait_depth_pngs_are_named_for_their_photo(self):
        depth = {"filename": "IMG_0042 depth map.png", "mime": "image/png",
                 "base64": base64.b64encode((FIXTURES / "sample.png").read_bytes()).decode()}
        staged = bridge_media.stage(bridge_media.decode([depth]), self.home)
        note = turns._media_notes(staged)
        self.assertIn("depth map (lighter is nearer)", note)
        self.assertIn('"IMG_0042"', note)

    def test_portrait_heic_says_it_carries_depth(self):
        staged, note = self.intake("sample-portrait.heic", "image/heic")
        facts = turns._image_facts([m for m in staged if not m.get("copy_of")][0])
        if not facts.get("depth"):
            self.skipTest("this pillow-heif doesn't expose auxiliary images: %r" % facts)
        self.assertIn("Portrait photo carrying a depth map", note)


if __name__ == "__main__":
    unittest.main()
