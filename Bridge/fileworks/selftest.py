"""Round-trips a real file of each kind through fileworks: writes it, reads it back, checks the content."""
import importlib.util
import io
import json
import sys
import tempfile
import zipfile
from pathlib import Path

results = {}


def check(name, fn):
    try:
        fn()
        results[name] = "ok"
    except Exception as e:  # report every failure, keep going
        results[name] = "FAIL: %s" % str(e).splitlines()[0][:120] if str(e) else "FAIL: %s" % type(e).__name__


d = Path(tempfile.mkdtemp(prefix="fileworks-"))


def xlsx():
    import openpyxl
    import pandas as pd
    wb = openpyxl.Workbook(); ws = wb.active; ws.append(["a", "b"]); ws.append([1, 2]); wb.save(d / "t.xlsx")
    assert pd.read_excel(d / "t.xlsx").iloc[0]["b"] == 2


def pptx():
    from pptx import Presentation
    p = Presentation(); s = p.slides.add_slide(p.slide_layouts[1]); s.shapes.title.text = "Hello deck"; p.save(d / "t.pptx")
    assert Presentation(d / "t.pptx").slides[0].shapes.title.text == "Hello deck"


def docx():
    import docx as dx
    doc = dx.Document(); doc.add_paragraph("Hello doc"); doc.save(d / "t.docx")
    assert dx.Document(d / "t.docx").paragraphs[0].text == "Hello doc"


def pdf():
    import fitz
    doc = fitz.open(); page = doc.new_page(); page.insert_text((72, 72), "Hello pdf"); doc.save(d / "t.pdf")
    assert "Hello pdf" in fitz.open(d / "t.pdf")[0].get_text()


def markitdown():
    from markitdown import MarkItDown
    md = MarkItDown()
    for f in ("t.xlsx", "t.pptx", "t.docx", "t.pdf"):
        text = md.convert(str(d / f)).text_content
        assert text.strip(), f


def heic():
    import pillow_heif
    from PIL import Image
    pillow_heif.register_heif_opener()
    Image.new("RGB", (8, 8), "red").save(d / "t.heic")
    assert Image.open(d / "t.heic").size == (8, 8)


def archive7z():
    import py7zr
    (d / "x.txt").write_text("seven")
    with py7zr.SevenZipFile(d / "t.7z", "w") as z:
        z.write(d / "x.txt", "x.txt")
    with py7zr.SevenZipFile(d / "t.7z") as z:
        assert "x.txt" in z.getnames()


def stl():
    import trimesh
    m = trimesh.creation.box((10, 20, 30)); m.export(d / "t.stl")
    assert abs(trimesh.load(d / "t.stl").volume - 6000) < 1e-6


def dxf():
    import ezdxf
    doc = ezdxf.new(); doc.modelspace().add_line((0, 0), (10, 0)); doc.saveas(d / "t.dxf")
    assert len(ezdxf.readfile(d / "t.dxf").modelspace()) == 1


def fasta():
    from Bio import SeqIO
    (d / "t.fasta").write_text(">s1\nACGT\n")
    assert str(next(SeqIO.parse(d / "t.fasta", "fasta")).seq) == "ACGT"


def smiles():
    from rdkit import Chem
    assert Chem.MolFromSmiles("CCO").GetNumAtoms() == 3


def parquet():
    import duckdb
    import pandas as pd
    pd.DataFrame({"x": [1, 2, 3]}).to_parquet(d / "t.parquet")
    assert duckdb.connect().execute("select sum(x) from '%s'" % (d / "t.parquet")).fetchone()[0] == 6


def gpx():
    import gpxpy
    g = gpxpy.gpx.GPX(); g.waypoints.append(gpxpy.gpx.GPXWaypoint(37.77, -122.42)); (d / "t.gpx").write_text(g.to_xml())
    assert gpxpy.parse((d / "t.gpx").read_text()).waypoints[0].latitude == 37.77


def audio_tags():
    import mutagen  # noqa: F401
    import soundfile as sf
    import numpy as np
    sf.write(d / "t.wav", np.zeros(800), 8000)
    assert sf.info(d / "t.wav").samplerate == 8000


for name, fn in [("xlsx", xlsx), ("pptx", pptx), ("docx", docx), ("pdf", pdf), ("markitdown", markitdown),
                 ("heic", heic), ("7z", archive7z), ("stl", stl), ("dxf", dxf), ("fasta", fasta),
                 ("smiles", smiles), ("parquet", parquet), ("gpx", gpx), ("wav", audio_tags)]:
    check(name, fn)

print(json.dumps(results, indent=1))
sys.exit(0 if all(v == "ok" for v in results.values()) else 1)
