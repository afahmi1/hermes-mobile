"""fileworks: build a real file of each kind and run every recipe this machine can run. Skips when fileworks is absent."""
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "Bridge" / "fileworks"))
import hint  # noqa: E402

PY = os.path.expanduser("~/.local/bin/fileworks-python")
MAKE = ("import openpyxl,docx,pptx,fitz,trimesh,ezdxf,pandas as pd,gpxpy\n"
        "wb=openpyxl.Workbook();wb.active.append([1,2]);wb.save('s.xlsx')\n"
        "x=docx.Document();x.add_paragraph('hi');x.save('d.docx')\n"
        "p=pptx.Presentation();p.slides.add_slide(p.slide_layouts[0]).shapes.title.text='T';p.save('p.pptx')\n"
        "f=fitz.open();f.new_page().insert_text((72,72),'hello');f.save('f.pdf')\n"
        "trimesh.creation.box((1,2,3)).export('m.stl')\n"
        "e=ezdxf.new();e.modelspace().add_line((0,0),(1,1));e.saveas('c.dxf')\n"
        "pd.DataFrame({'x':[1,2]}).to_parquet('t.parquet')\n"
        "open('s.fasta','w').write('>a\\nACGT\\n')\n"
        "g=gpxpy.gpx.GPX();t=gpxpy.gpx.GPXTrack();g.tracks.append(t);s=gpxpy.gpx.GPXTrackSegment();t.segments.append(s)\n"
        "s.points+=[gpxpy.gpx.GPXTrackPoint(37.7,-122.4),gpxpy.gpx.GPXTrackPoint(37.8,-122.4)];open('r.gpx','w').write(g.to_xml())\n")
FILES = ["v.mov", "a.m4a", "i.png", "f.pdf", "s.xlsx", "d.docx", "p.pptx", "z.zip", "t.parquet", "m.stl", "c.dxf",
         "s.fasta", "r.gpx"]


@unittest.skipUnless(os.path.exists(PY) and shutil.which("ffmpeg"), "fileworks or ffmpeg not installed")
class FileworksRecipes(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.d = pathlib.Path(tempfile.mkdtemp(prefix="fileworks-test-"))
        run = lambda c: subprocess.run(c, shell=True, cwd=cls.d, capture_output=True, text=True, timeout=300)
        run("ffmpeg -v error -f lavfi -i testsrc=d=25:s=640x360 -f lavfi -i sine=d=25 -shortest -y v.mov"
            " && ffmpeg -v error -i v.mov -vn -y a.m4a && ffmpeg -v error -i v.mov -frames:v 1 -y i.png"
            " && zip -q z.zip i.png")
        subprocess.run([PY, "-c", MAKE], cwd=cls.d, check=True, capture_output=True, timeout=300)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.d, ignore_errors=True)

    def test_every_ready_recipe_runs(self):
        # Hermes' own PYTHONPATH must not break anything: simulate the bridge's environment.
        env = dict(os.environ, PYTHONPATH=os.pathsep.join(p for p in sys.path if "site-packages" in p))
        ran = 0
        for name in FILES:
            ready, _ = hint.hints(self.d / name, limit=50)
            for r in ready:
                if "'term'" in r["run"]:
                    continue
                out = self.d / ("out-" + name); out.mkdir(exist_ok=True)
                p = subprocess.run(r["run"].replace("$OUT", str(out)), shell=True, cwd=self.d, env=env,
                                   capture_output=True, text=True, timeout=300)
                with self.subTest(file=name, recipe=r["does"]):
                    self.assertEqual(p.returncode, 0, (p.stderr or p.stdout)[-400:])
                    self.assertTrue(p.stdout.strip() or any(out.iterdir()), "recipe produced nothing")
                ran += 1
        self.assertGreater(ran, 30)

    def test_note_is_a_fallback_and_scoped(self):
        note = hint.note(self.d / "s.fasta")
        self.assertIn("If you don't already have a better way", note)
        self.assertIn("SeqIO", note)
        self.assertNotIn("gemmi", note)  # structure recipes are for pdb/cif only
        self.assertNotIn("pysam", note)

    def test_unknown_bytes_get_identified(self):
        f = self.d / "mystery"; f.write_bytes(os.urandom(512))
        self.assertIn("file -b", hint.note(f))


if __name__ == "__main__":
    unittest.main()
