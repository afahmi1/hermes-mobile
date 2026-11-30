"""Real files of every kind the digest reads, made from scratch (nothing large is committed). Runs under
fileworks-python, which has the libraries that write them; LibreOffice, pandoc and FreeCAD make the formats only
they can write, and those fixtures are skipped (and reported) where the tool is missing.

    fileworks-python Tests/file_fixtures.py <out dir>      prints {"made": {name: path}, "skipped": {name: why}}

Each fixture carries a fact a test can look for (a heading, a sheet name, a number, a URL in a picture), listed in
EXPECT so the tests and this file can't drift apart.
"""
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

EXPECT = {
    "report.docx": ["Quarterly report", "Widgets", "1,204"],
    "report.pdf": ["Page 1", "Quarterly report", "Widgets"],
    "scan.pdf": ["scan.atlas-demo.dev/invoice/88"],
    "deck.pptx": ["Launch plan", "Timeline", "Risks"],
    "budget.xlsx": ["Costs", "Revenue", "Servers"],
    "notes.odt": ["Quarterly report"],
    "legacy.doc": ["Quarterly report"],
    "memo.rtf": ["Ship it on Friday"],
    "book.epub": ["Chapter One"],
    "page.html": ["Pricing", "Pro plan"],
    "analysis.ipynb": ["Load the data", "import pandas"],
    "mail.eml": ["Invoice for November", "billing@example.com", "lines.csv"],
    "data.csv": ["city", "Lisbon", "3 rows"],
    "data.parquet": ["temperature", "4 rows"],
    "app.sqlite": ["users", "orders"],
    "records.json": ["array of 3 objects", "email"],
    "events.jsonl": ["JSON Lines, 3 records"],
    "arrays.h5": ["measurements/voltage"],
    "matrix.npz": ["weights"],
    "ride.gpx": ["GPS track"],
    "places.geojson": ["Geographic data: 2 features"],
    "bundle.zip": ["Archive", "readme.txt", "nested.csv", "Quarterly report"],
    "bracket.stl": ["10.00 x 20.00 x 30.00", "watertight", "volume 6000"],
    "plate.3mf": ["3MF", "40.00 x 40.00 x 5.00"],
    "part.obj": ["OBJ"],
    "scene.glb": ["GLB"],
    "drawing.dxf": ["2D drawing", "LINE", "CIRCLE", "Bracket A"],
    "block.step": ["CAD model (STEP)", "10.00 x 20.00 x 30.00"],
    "genes.fasta": ["nucleotide", "2 records", "GC"],
    "reads.fastq": ["FASTQ", "3 records"],
    "plasmid.gb": ["GenBank", "CDS"],
    "peptide.pdb": ["chain", "AGS", "3 atoms"],
    "calls.vcf": ["Variant calls: 3 records", "2 SNVs"],
    "aligned.bam": ["alignments", "chr1"],
    "cells.h5ad": ["AnnData: 50 observations", "cell_type"],
    "drugs.sdf": ["2 molecules", "C9H8O4"],
    "drugs.smi": ["3 molecules"],
    "scan.dcm": ["DICOM CT", "not shown"],
    "photo.jpg": ["37.77", "-122.41", "Zayd Phone 1"],
    "sign.png": ["OPEN 24 HOURS"],
}


def font(size):
    from PIL import ImageFont
    for name in ("/System/Library/Fonts/Helvetica.ttc", "/System/Library/Fonts/SFNS.ttf",
                 "C:/Windows/Fonts/arial.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"):
        try:
            return ImageFont.truetype(name, size)
        except OSError:
            continue
    return ImageFont.load_default()


def soffice():
    for c in (shutil.which("soffice"), "/Applications/LibreOffice.app/Contents/MacOS/soffice"):
        if c and Path(c).exists():
            return c
    return None


def lo_convert(src, to, out):
    profile = Path(tempfile.mkdtemp())
    try:
        subprocess.run([soffice(), "-env:UserInstallation=" + profile.as_uri(), "--headless", "--convert-to", to,
                        "--outdir", str(out), str(src)], capture_output=True, timeout=240, check=True)
    finally:
        shutil.rmtree(profile, ignore_errors=True)


def make_all(out: Path):
    out.mkdir(parents=True, exist_ok=True)
    made, skipped = {}, {}

    def ok(name):
        made[name] = str(out / name)

    # ---- documents
    import docx
    d = docx.Document()
    d.add_heading("Quarterly report", 0)
    d.add_heading("Sales", 1)
    d.add_paragraph("Widgets sold well this quarter.")
    t = d.add_table(rows=3, cols=2)
    for r, (a, b) in enumerate((("Product", "Units"), ("Widgets", "1,204"), ("Gadgets", "310"))):
        t.cell(r, 0).text, t.cell(r, 1).text = a, b
    d.save(out / "report.docx")
    ok("report.docx")

    from pptx import Presentation
    deck = Presentation()
    for title, body in (("Launch plan", "Ship the beta"), ("Timeline", "Week 1 to week 6"), ("Risks", "Supply chain")):
        slide = deck.slides.add_slide(deck.slide_layouts[1])
        slide.shapes.title.text = title
        slide.placeholders[1].text = body
    deck.slides[0].notes_slide.notes_text_frame.text = "Mention the waitlist"
    deck.save(out / "deck.pptx")
    ok("deck.pptx")

    import openpyxl
    wb = openpyxl.Workbook()
    ws = wb.active
    ws.title = "Costs"
    for row in (("Item", "Monthly"), ("Servers", 1200), ("Licences", 300)):
        ws.append(row)
    ws2 = wb.create_sheet("Revenue")
    for row in (("Month", "Amount"), ("Jan", 5000), ("Feb", 6100)):
        ws2.append(row)
    wb.save(out / "budget.xlsx")
    ok("budget.xlsx")

    if soffice():
        try:
            lo_convert(out / "report.docx", "pdf", out)
            ok("report.pdf")
            work = Path(tempfile.mkdtemp())
            lo_convert(out / "report.docx", "odt", work)
            shutil.move(str(work / "report.odt"), out / "notes.odt")
            ok("notes.odt")
            lo_convert(out / "report.docx", "doc", work)
            shutil.move(str(work / "report.doc"), out / "legacy.doc")
            ok("legacy.doc")
        except Exception as exc:
            skipped["LibreOffice fixtures"] = str(exc)[:120]
    else:
        skipped["report.pdf, notes.odt, legacy.doc"] = "LibreOffice is not installed"
        import pymupdf
        doc = pymupdf.open()
        page = doc.new_page()
        page.insert_text((72, 72), "Quarterly report", fontsize=20)
        page.insert_text((72, 110), "Widgets 1,204")
        doc.save(out / "report.pdf")
        ok("report.pdf")

    # A scanned page: the text exists only as pixels.
    from PIL import Image, ImageDraw
    import pymupdf
    img = Image.new("RGB", (1700, 2200), "white")
    draw = ImageDraw.Draw(img)
    draw.text((150, 200), "INVOICE 88", fill="black", font=font(90))
    draw.text((150, 400), "Pay at scan.atlas-demo.dev/invoice/88", fill="black", font=font(56))
    draw.text((150, 520), "Total due: $412.50", fill="black", font=font(56))
    png = out / ".scan.png"
    img.save(png)
    doc = pymupdf.open()
    page = doc.new_page(width=612, height=792)
    page.insert_image(page.rect, filename=str(png))
    doc.save(out / "scan.pdf")
    png.unlink()
    ok("scan.pdf")

    pandoc = shutil.which("pandoc")
    md = out / ".memo.md"
    md.write_text("# Memo\n\nShip it on Friday.\n\n# Chapter One\n\nIt was a quiet launch.\n")
    if pandoc:
        subprocess.run([pandoc, str(md), "-o", str(out / "memo.rtf"), "-s"], check=True)
        ok("memo.rtf")
        subprocess.run([pandoc, str(md), "-o", str(out / "book.epub"), "--metadata", "title=Launch"], check=True)
        ok("book.epub")
    else:
        skipped["memo.rtf, book.epub"] = "pandoc is not installed"
    md.unlink()

    (out / "page.html").write_text("<html><body><h1>Pricing</h1><table><tr><th>Plan</th><th>Price</th></tr>"
                                   "<tr><td>Pro plan</td><td>$20</td></tr></table></body></html>")
    ok("page.html")

    import nbformat
    nb = nbformat.v4.new_notebook()
    nb.cells = [nbformat.v4.new_markdown_cell("# Load the data"), nbformat.v4.new_code_cell("import pandas as pd")]
    nbformat.write(nb, str(out / "analysis.ipynb"))
    ok("analysis.ipynb")

    from email.message import EmailMessage
    msg = EmailMessage()
    msg["From"], msg["To"], msg["Subject"] = "billing@example.com", "zayd@example.com", "Invoice for November"
    msg["Date"] = "Sat, 29 Nov 2026 10:00:00 -0800"
    msg.set_content("Hi,\n\nThe November invoice is attached.\n")
    msg.add_attachment(b"item,amount\nhosting,12.00\n", maintype="text", subtype="csv", filename="lines.csv")
    (out / "mail.eml").write_bytes(bytes(msg))
    ok("mail.eml")

    # ---- data
    (out / "data.csv").write_text("city,temp_c,rain_mm\nLisbon,21.5,0\nOslo,4.0,12.5\nLima,18.2,0.4\n")
    ok("data.csv")
    import pandas as pd
    pd.DataFrame({"station": ["a", "b", "c", "d"], "temperature": [20.1, 19.5, 22.0, 18.7]}).to_parquet(out / "data.parquet")
    ok("data.parquet")
    (out / "app.sqlite").unlink(missing_ok=True)
    con = sqlite3.connect(out / "app.sqlite")
    con.executescript("create table users(id integer primary key, email text); insert into users(email) values "
                      "('a@example.com'),('b@example.com'); create table orders(id integer primary key, user_id int, "
                      "total real); insert into orders(user_id,total) values (1, 9.5);")
    con.commit()
    con.close()
    ok("app.sqlite")
    (out / "records.json").write_text(json.dumps([{"id": i, "email": "u%d@example.com" % i} for i in range(3)]))
    ok("records.json")
    (out / "events.jsonl").write_text("\n".join(json.dumps({"event": e, "n": i}) for i, e in enumerate(("open", "click", "close"))))
    ok("events.jsonl")
    import h5py
    import numpy as np
    with h5py.File(out / "arrays.h5", "w") as f:
        g = f.create_group("measurements")
        g.create_dataset("voltage", data=np.linspace(0, 1, 100))
        g.attrs["units"] = "V"
    ok("arrays.h5")
    np.savez(out / "matrix.npz", weights=np.ones((3, 4)), bias=np.zeros(4))
    ok("matrix.npz")
    import gpxpy
    import gpxpy.gpx
    g = gpxpy.gpx.GPX()
    track = gpxpy.gpx.GPXTrack()
    seg = gpxpy.gpx.GPXTrackSegment()
    import datetime
    t0 = datetime.datetime(2026, 11, 29, 8, 0, 0)
    for i in range(20):
        seg.points.append(gpxpy.gpx.GPXTrackPoint(37.77 + i * 0.001, -122.42 + i * 0.001, elevation=10 + i,
                                                  time=t0 + datetime.timedelta(seconds=30 * i)))
    track.segments.append(seg)
    g.tracks.append(track)
    (out / "ride.gpx").write_text(g.to_xml())
    ok("ride.gpx")
    (out / "places.geojson").write_text(json.dumps({"type": "FeatureCollection", "features": [
        {"type": "Feature", "properties": {"name": "Ferry Building"}, "geometry": {"type": "Point", "coordinates": [-122.3937, 37.7955]}},
        {"type": "Feature", "properties": {"name": "Coit Tower"}, "geometry": {"type": "Point", "coordinates": [-122.4058, 37.8024]}}]}))
    ok("places.geojson")

    # ---- archive: readable files, a nested document, and an entry that tries to escape the folder
    with zipfile.ZipFile(out / "bundle.zip", "w") as z:
        z.writestr("docs/readme.txt", "Start here.\n")
        z.writestr("data/nested.csv", "a,b\n1,2\n")
        z.write(out / "report.docx", "docs/report.docx")
        z.writestr("../escape.txt", "should never land outside")
        z.writestr("bin/tool.exe", b"MZ" + b"\0" * 100)
    ok("bundle.zip")

    # ---- 3D and CAD
    import trimesh
    trimesh.creation.box((10, 20, 30)).apply_translation((5, 10, 15)).export(out / "bracket.stl")
    ok("bracket.stl")
    try:
        trimesh.creation.box((40, 40, 5)).export(out / "plate.3mf")
        ok("plate.3mf")
    except Exception as exc:
        skipped["plate.3mf"] = str(exc)[:120]
    trimesh.creation.icosphere(subdivisions=2, radius=8).export(out / "part.obj")
    ok("part.obj")
    scene = trimesh.Scene([trimesh.creation.box((5, 5, 5)), trimesh.creation.cylinder(radius=2, height=10)])
    scene.export(out / "scene.glb")
    ok("scene.glb")
    import ezdxf
    dxf = ezdxf.new(setup=True)
    dxf.header["$INSUNITS"] = 4
    m = dxf.modelspace()
    m.add_line((0, 0), (100, 0))
    m.add_line((100, 0), (100, 50))
    m.add_circle((50, 25), 10)
    m.add_text("Bracket A", dxfattribs={"height": 5}).set_placement((10, 40))
    dxf.saveas(out / "drawing.dxf")
    ok("drawing.dxf")
    freecad = next((c for c in (shutil.which("freecadcmd"), "/Applications/FreeCAD.app/Contents/Resources/bin/freecadcmd")
                    if c and Path(c).exists()), None)
    if freecad:
        script = out / ".step.py"
        script.write_text("import Part\nPart.makeBox(10, 20, 30).exportStep(%r)\n" % str(out / "block.step"))
        subprocess.run([freecad, str(script)], capture_output=True, timeout=300)
        script.unlink()
        if (out / "block.step").exists():
            ok("block.step")
        else:
            skipped["block.step"] = "FreeCAD did not write it"
    else:
        skipped["block.step"] = "FreeCAD is not installed"

    # ---- biology and chemistry
    (out / "genes.fasta").write_text(">gene1 test\nATGCGCGCAATT\n>gene2\nATATATGGCC\n")
    ok("genes.fasta")
    (out / "reads.fastq").write_text("".join("@r%d\nACGTACGT\n+\nIIIIIIII\n" % i for i in range(3)))
    ok("reads.fastq")
    from Bio.Seq import Seq
    from Bio.SeqFeature import FeatureLocation, SeqFeature
    from Bio.SeqRecord import SeqRecord
    from Bio import SeqIO
    rec = SeqRecord(Seq("ATGAAATTTGGGCCCTAA" * 10), id="pDEMO", name="pDEMO", description="demo plasmid",
                    annotations={"molecule_type": "DNA", "organism": "synthetic construct"})
    rec.features.append(SeqFeature(FeatureLocation(0, 18), type="CDS"))
    SeqIO.write(rec, out / "plasmid.gb", "genbank")
    ok("plasmid.gb")
    atoms = []
    for i, (res, x) in enumerate((("ALA", 0.0), ("GLY", 3.8), ("SER", 7.6)), 1):
        atoms.append("ATOM  %5d  CA  %s A%4d    %8.3f%8.3f%8.3f  1.00  0.00           C" % (i, res, i, x, 0.0, 0.0))
    (out / "peptide.pdb").write_text("HEADER    DEMO PEPTIDE\n" + "\n".join(atoms) + "\nEND\n")
    ok("peptide.pdb")
    (out / "calls.vcf").write_text(
        "##fileformat=VCFv4.2\n##contig=<ID=chr1,length=1000>\n"
        "##INFO=<ID=DP,Number=1,Type=Integer,Description=\"Depth\">\n"
        "##FORMAT=<ID=GT,Number=1,Type=String,Description=\"Genotype\">\n"
        "#CHROM\tPOS\tID\tREF\tALT\tQUAL\tFILTER\tINFO\tFORMAT\tS1\n"
        "chr1\t10\t.\tA\tG\t50\tPASS\tDP=10\tGT\t0/1\n"
        "chr1\t20\t.\tC\tT\t60\tPASS\tDP=12\tGT\t1/1\n"
        "chr1\t30\t.\tAT\tA\t40\tPASS\tDP=8\tGT\t0/1\n")
    ok("calls.vcf")
    import pysam
    header = {"HD": {"VN": "1.6", "SO": "coordinate"}, "SQ": [{"SN": "chr1", "LN": 1000}]}
    with pysam.AlignmentFile(str(out / "aligned.bam"), "wb", header=header) as bam:
        for i in range(5):
            a = pysam.AlignedSegment()
            a.query_name, a.query_sequence, a.flag = "r%d" % i, "ACGTACGTAC", 0
            a.reference_id, a.reference_start, a.mapping_quality = 0, 100 + i * 10, 60
            a.cigartuples, a.query_qualities = [(0, 10)], pysam.qualitystring_to_array("IIIIIIIIII")
            bam.write(a)
    ok("aligned.bam")
    import anndata
    ad = anndata.AnnData(X=np.random.default_rng(0).poisson(1.0, (50, 20)).astype("float32"),
                         obs=pd.DataFrame({"cell_type": pd.Categorical(["T"] * 30 + ["B"] * 20)}, index=["c%d" % i for i in range(50)]),
                         var=pd.DataFrame(index=["g%d" % i for i in range(20)]))
    ad.write_h5ad(out / "cells.h5ad")
    ok("cells.h5ad")
    from rdkit import Chem
    w = Chem.SDWriter(str(out / "drugs.sdf"))
    for name, smi in (("aspirin", "CC(=O)OC1=CC=CC=C1C(=O)O"), ("caffeine", "CN1C=NC2=C1C(=O)N(C(=O)N2C)C")):
        mol = Chem.MolFromSmiles(smi)
        mol.SetProp("_Name", name)
        w.write(mol)
    w.close()
    ok("drugs.sdf")
    (out / "drugs.smi").write_text("CCO ethanol\nc1ccccc1 benzene\nCC(=O)O acetic\n")
    ok("drugs.smi")
    import pydicom
    from pydicom.dataset import FileDataset, FileMetaDataset
    from pydicom.uid import ExplicitVRLittleEndian, generate_uid
    meta = FileMetaDataset()
    meta.MediaStorageSOPClassUID, meta.MediaStorageSOPInstanceUID = "1.2.840.10008.5.1.4.1.1.2", generate_uid()
    meta.TransferSyntaxUID = ExplicitVRLittleEndian
    ds = FileDataset(str(out / "scan.dcm"), {}, file_meta=meta, preamble=b"\0" * 128)
    ds.Modality, ds.PatientName, ds.PatientID, ds.StudyDescription = "CT", "Doe^Jane", "12345", "Head CT"
    ds.Rows, ds.Columns, ds.SamplesPerPixel, ds.PhotometricInterpretation = 64, 64, 1, "MONOCHROME2"
    ds.BitsAllocated, ds.BitsStored, ds.HighBit, ds.PixelRepresentation = 16, 16, 15, 0
    yy, xx = np.mgrid[0:64, 0:64]
    ds.PixelData = ((np.hypot(yy - 32, xx - 32) < 20) * 1000).astype("uint16").tobytes()
    ds.save_as(out / "scan.dcm", enforce_file_format=True)
    ok("scan.dcm")

    # ---- images: EXIF with GPS, and a sign to read
    import piexif
    photo = Image.new("RGB", (800, 600), (90, 140, 200))

    def rational(x):
        d = int(x)
        m = int((x - d) * 60)
        s = round(((x - d) * 60 - m) * 60 * 100)
        return ((d, 1), (m, 1), (s, 100))

    exif = {"0th": {piexif.ImageIFD.Make: b"Zayd", piexif.ImageIFD.Model: b"Zayd Phone 1"},
            "Exif": {piexif.ExifIFD.DateTimeOriginal: b"2026:11:29 09:30:00"},
            "GPS": {piexif.GPSIFD.GPSLatitudeRef: b"N", piexif.GPSIFD.GPSLatitude: rational(37.7749),
                    piexif.GPSIFD.GPSLongitudeRef: b"W", piexif.GPSIFD.GPSLongitude: rational(122.4194)}}
    photo.save(out / "photo.jpg", "JPEG", exif=piexif.dump(exif))
    ok("photo.jpg")
    sign = Image.new("RGB", (1200, 500), "white")
    ImageDraw.Draw(sign).text((80, 180), "OPEN 24 HOURS", fill="black", font=font(120))
    sign.save(out / "sign.png")
    ok("sign.png")
    return {"made": made, "skipped": skipped}


if __name__ == "__main__":
    print(json.dumps(make_all(Path(sys.argv[1]))))
