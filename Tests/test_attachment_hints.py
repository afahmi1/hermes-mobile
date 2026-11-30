"""Every received file's note ends with fileworks' recipes (Bridge/fileworks/hint.py): ways to open it that work on
this machine, phrased as a fallback, never instead of the file itself. Files go through the real receive path
(decode, stage) the way a send does."""
import _isolation  # noqa: F401
import base64
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "Bridge"))
sys.path.insert(0, str(ROOT / "Bridge" / "fileworks"))

import bridge_media  # noqa: E402
import bridge_turns as turns  # noqa: E402
import hint  # noqa: E402

FIXTURES = Path(__file__).resolve().parent / "fixtures" / "iphone"


class AttachmentHintTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def receive(self, name, data, mime):
        frames = bridge_media.decode([{"filename": name, "mime": mime, "base64": base64.b64encode(data).decode()}],
                                     clips=False)
        staged = turns._video_files(bridge_media.stage(frames, self.home))
        return staged[0], turns._media_notes(staged)

    def assert_recipes(self, item, note):
        ready, _missing = hint.hints(item["path"])
        self.assertTrue(ready, "no recipe is installed here for %s" % item["path"])
        self.assertIn("If you don't already have a better way to open it", note)
        for recipe in ready:
            self.assertIn(recipe["does"], note)
            self.assertIn(recipe["run"], note)          # the exact command, with this file's real path
        self.assertIn(item["path"], note)               # the file itself is still handed over
        self.assertIn("already installed on this computer", note)

    def xlsx_bytes(self):
        import io
        import zipfile
        # A minimal workbook written by hand: the test needs no openpyxl in Hermes's Python.
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            z.writestr("[Content_Types].xml", '<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
                       '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
                       '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
                       '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>')
            z.writestr("_rels/.rels", '<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                       '<Relationship Id="r1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>')
            z.writestr("xl/workbook.xml", '<?xml version="1.0"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
                       'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Costs" sheetId="1" r:id="rId1"/></sheets></workbook>')
            z.writestr("xl/_rels/workbook.xml.rels", '<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                       '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>')
            z.writestr("xl/worksheets/sheet1.xml", '<?xml version="1.0"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
                       '<sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>Servers</t></is></c><c r="B1"><v>1200</v></c></row></sheetData></worksheet>')
        return buf.getvalue()

    def test_a_workbook_gets_its_recipes(self):
        item, note = self.receive("budget.xlsx", self.xlsx_bytes(),
                                  "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
        self.assert_recipes(item, note)
        self.assertIn("markitdown", note)

    def test_a_video_gets_its_recipes(self):
        item, note = self.receive("IMG_0001.mov", (FIXTURES / "sample.mov").read_bytes(), "video/quicktime")
        self.assert_recipes(item, note)
        self.assertIn("ffprobe", note)
        self.assertNotIn("drawtext", note)             # Homebrew's ffmpeg doesn't have it

    def test_a_fasta_gets_its_recipes(self):
        item, note = self.receive("genes.fasta", b">gene1\nATGCGC\n>gene2\nATAT\n", "application/octet-stream")
        self.assert_recipes(item, note)
        self.assertIn("SeqIO", note)

    def test_an_unknown_blob_gets_the_file_check(self):
        import hashlib
        noise = b"".join(hashlib.sha256(b"%d" % i).digest() for i in range(128))   # `file` says "data"
        item, note = self.receive("mystery.blob", noise, "application/octet-stream")
        self.assertIn("file -b", note)
        self.assertIn(item["path"], note)

    def test_a_blob_that_merely_looks_like_an_image_still_leads_with_the_file_check(self):
        # `file` calls this counting pattern a 3340 x 3854 Targa image. A guess from bytes must not crowd out the
        # check that says what the file really is.
        item, note = self.receive("mystery.blob", bytes(range(256)) * 8, "application/octet-stream")
        hints = note.split("If you don't already have a better way to open it", 1)[1]
        self.assertIn("file -b", hints.splitlines()[1])

    def test_a_photo_the_model_sees_gets_no_recipes(self):
        item, note = self.receive("IMG_0001.jpeg", (FIXTURES / "sample.jpeg").read_bytes(), "image/jpeg")
        self.assertTrue(item.get("native", True))
        self.assertNotIn("If you don't already have a better way", note)
        self.assertNotIn("already installed on this computer", note)


if __name__ == "__main__":
    unittest.main()
