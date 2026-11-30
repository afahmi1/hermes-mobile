"""Universal media for every other file: documents, archives, 3D/CAD, bio/chem, data and images are read by the
fileworks worker into a digest, and each model gets the part it can use. Real fixtures from file_fixtures.py
(made under fileworks-python); skipped cleanly where the fileworks environment isn't installed."""
import _isolation  # noqa: F401  (state dir, hence the digest cache, in a temp folder)
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "Bridge"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import bridge_digest as bd  # noqa: E402
import bridge_media_plan as plan  # noqa: E402
from file_fixtures import EXPECT  # noqa: E402

FILEWORKS = bd.fileworks()


@unittest.skipUnless(FILEWORKS, "the fileworks environment (Bridge/fileworks/install.sh) is not installed")
class FileDigestTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp(prefix="file-digest-"))
        done = subprocess.run([FILEWORKS, str(Path(__file__).with_name("file_fixtures.py")), str(cls.tmp / "files")],
                              capture_output=True, text=True, timeout=900)
        cls.made = json.loads(done.stdout.strip().splitlines()[-1])["made"]
        cls.dirs = {name: bd.ensure(Path(path), name=name) for name, path in cls.made.items()}
        cls.status = {name: bd.wait(d, 600) for name, d in cls.dirs.items()}

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_every_kind_is_read_with_its_key_facts(self):
        self.assertGreaterEqual(len(self.made), 30, "too many fixtures could not be made here")
        for name, expected in EXPECT.items():
            if name not in self.made:
                continue
            with self.subTest(name):
                s = self.status[name]
                self.assertEqual(s.get("state"), "done", s)
                text = (self.dirs[name] / "digest.md").read_text().lower()
                for fact in expected:
                    if fact == "OPEN 24 HOURS" and not bd.helper() and not bd.tool("tesseract"):
                        continue
                    self.assertIn(fact.lower(), text, name)
                self.assertEqual(bd.file_facts(self.dirs[name]).get("problems"), [], name)

    def test_documents_get_page_and_slide_pictures(self):
        deck = bd.file_facts(self.dirs["deck.pptx"])
        self.assertEqual(deck["slide_titles"], ["Launch plan", "Timeline", "Risks"])
        if bd.tool("soffice") or Path("/Applications/LibreOffice.app").exists():
            self.assertEqual([p["label"] for p in deck["previews"]], ["slide 1", "slide 2", "slide 3"])
            sheets = bd.file_facts(self.dirs["budget.xlsx"])
            self.assertEqual([s["name"] for s in sheets["sheets"]], ["Costs", "Revenue"])
        pdf = bd.file_facts(self.dirs["report.pdf"])
        self.assertEqual(pdf["pages"], 1)
        self.assertIn("## Page 1", (self.dirs["report.pdf"] / "digest.md").read_text())

    def test_a_scanned_page_is_read_by_ocr(self):
        if not (bd.helper() or bd.tool("tesseract")):
            self.skipTest("no OCR engine")
        facts = bd.file_facts(self.dirs["scan.pdf"])
        self.assertEqual(facts["scanned_pages"], 1)
        text = (self.dirs["scan.pdf"] / "digest.md").read_text()
        self.assertIn("Text read from the pictures", text)
        self.assertIn("412.50", text)

    def test_archives_never_write_outside_and_skip_programs(self):
        d = self.dirs["bundle.zip"]
        extracted = sorted(p.name for p in (d / "contents").iterdir())
        self.assertIn("escape.txt", extracted)                  # flattened into the folder, not ../
        self.assertNotIn("tool.exe", extracted)                 # listed, never unpacked
        self.assertFalse((d.parent / "escape.txt").exists())
        self.assertTrue(all(p.parent == d / "contents" for p in (d / "contents").iterdir()))

    def test_dicom_identifiers_are_withheld(self):
        text = (self.dirs["scan.dcm"] / "digest.md").read_text()
        self.assertNotIn("Doe", text)
        self.assertNotIn("12345", text)
        self.assertIn("PatientName", text)

    def test_photo_details_carry_gps_and_the_text_in_it(self):
        import bridge_turns as turns
        photo = {"path": self.made["photo.jpg"], "name": "photo.jpg", "mime": "image/jpeg",
                 "digest": str(self.dirs["photo.jpg"])}
        line = turns._photo_detail(photo)
        self.assertIn("37.77490, -122.41940", line)
        self.assertIn("maps.apple.com", line)
        if bd.helper() or bd.tool("tesseract"):
            sign = {"path": self.made["sign.png"], "name": "sign.png", "mime": "image/png",
                    "digest": str(self.dirs["sign.png"])}
            self.assertIn("OPEN 24 HOURS", turns._photo_detail(sign))

    def item(self, name, mime="application/octet-stream"):
        path = Path(self.made[name])
        return {"path": str(path), "name": name, "mime": mime, "size": path.stat().st_size, "digest": str(self.dirs[name])}

    def test_text_models_get_the_content_and_the_toolbox(self):
        import bridge_turns as turns
        note = turns._media_notes([self.item("budget.xlsx")], caps={"images": "text"})
        self.assertIn("Workbook, 2 sheets", note)
        self.assertIn("Servers", note)
        self.assertIn("fileworks-python", note)          # from fileworks' own recipes for a workbook
        self.assertIn("rather than installing packages", note)
        self.assertNotIn("Attached so you can see them", note)

    def test_image_models_get_slide_pictures_within_budget(self):
        if not bd.file_facts(self.dirs["deck.pptx"]).get("previews"):
            self.skipTest("no LibreOffice for slide pictures")
        import bridge_turns as turns
        home = self.tmp / "home"
        caps = {"images": "native", "video_input": False, "video_tool": False, "family": "anthropic"}
        media = [self.item("deck.pptx")]
        extra = turns.attach_sheets(home, media, caps)
        self.assertEqual([m["label"] for m in extra], ["slide 1", "slide 2", "slide 3"])
        self.assertTrue(all(Path(m["path"]).is_file() and m["native"] for m in extra))
        note = turns._media_notes(media + extra, caps=caps)
        self.assertIn("Attached so you can see them: slide 1, slide 2, slide 3", note)
        chosen, total, cost = plan.choose_previews(self.dirs["deck.pptx"], "anthropic", 2500, 10)
        self.assertEqual(total, 3)
        self.assertLessEqual(cost, 2500)
        self.assertLess(len(chosen), 3)

    def test_a_small_csv_also_arrives_as_sent(self):
        import bridge_turns as turns
        note = turns._media_notes([self.item("data.csv", "text/csv")], caps={"images": "text"})
        self.assertIn("3 rows x 3 columns", note)
        self.assertIn("[Content of data.csv, as sent]", note)

    def test_an_empty_file_fails_plainly(self):
        empty = self.tmp / "empty.docx"
        empty.write_bytes(b"")
        s = bd.wait(bd.ensure(empty, name="empty.docx"), 60)
        self.assertEqual(s["state"], "failed")
        self.assertIn("empty", s["error"])

    def test_a_damaged_document_says_so(self):
        broken = self.tmp / "broken.xlsx"
        broken.write_bytes(b"PK\x03\x04 this is not really a workbook")
        d = bd.ensure(broken, name="broken.xlsx")
        s = bd.wait(d, 120)
        self.assertIn(s["state"], ("done", "failed"))
        facts = bd.file_facts(d)
        self.assertTrue(facts.get("problems") or s.get("error"), "a damaged file must not read as fine")


class ClassifyTests(unittest.TestCase):
    def test_kinds(self):
        if not FILEWORKS:
            self.assertIsNone(bd.classify("a.docx"))
            return
        for name, kind in (("a.docx", "document"), ("b.KEY", "document"), ("c.tar.gz", "archive"), ("d.step", "model3d"),
                           ("e.fa", "bio"), ("f.parquet", "data"), ("g.dng", "image"), ("h.mov", "video"),
                           ("i.m4a", "audio"), ("j.txt", None), ("k", None)):
            self.assertEqual(bd.classify(name), kind, name)
        self.assertEqual(bd.classify("photo", "image/heic"), "image")


if __name__ == "__main__":
    unittest.main()
