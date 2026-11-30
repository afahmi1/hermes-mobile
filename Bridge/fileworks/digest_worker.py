#!/usr/bin/env python3
"""digest_worker: turn one file into something any model can read. Runs under fileworks-python (never Hermes's
own Python), called by the bridge's media digest (Bridge/bridge_digest.py) for every file that isn't video or audio.

    fileworks-python digest_worker.py <file> <out dir> [--kind KIND] [--pages N] [--depth D]

Writes into <out dir>:
    extract.md     the file as Markdown: tables kept, slide titles, sheet names, page numbers
    facts.json     {"kind", "summary", ...kind-specific facts, "previews": [{"path", "label"}], "needs_ocr": [...]}
    previews/      PNG or JPEG pictures for image models: first pages or slides, a 3D render, a molecule grid,
                   a developed RAW photo, a DICOM slice, a map of a track
Prints progress as JSON lines ({"progress": 0.4, "label": "pages"}) on stdout. Exit 0 even when a part fails: the
failure is in facts["problems"]. Nothing here uploads anything or downloads a model.
"""
from __future__ import annotations

import argparse
import contextlib
import io
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import warnings
from pathlib import Path

warnings.filterwarnings("ignore")

KINDS = {
    "document": {"pdf", "docx", "docm", "dotx", "doc", "pptx", "ppsx", "potx", "ppt", "pps", "xlsx", "xlsm", "xltx",
                 "xls", "xlsb", "epub", "html", "htm", "xhtml", "msg", "eml", "ipynb", "rtf", "odt", "ods", "odp", "odg",
                 "pages", "numbers", "key", "wpd", "pub", "vsdx"},
    "archive": {"zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "tbz", "tbz2", "xz", "txz", "zst", "tzst", "cpio", "iso"},
    "model3d": {"stl", "obj", "ply", "glb", "gltf", "3mf", "off", "step", "stp", "iges", "igs", "dxf"},
    "bio": {"fasta", "fa", "fna", "faa", "ffn", "frn", "fastq", "fq", "gb", "gbk", "genbank", "gbff", "pdb", "cif",
            "mmcif", "ent", "bam", "sam", "cram", "vcf", "bcf", "h5ad", "sdf", "mol", "mol2", "smi", "smiles", "dcm",
            "dicom"},
    "data": {"parquet", "pq", "feather", "arrow", "ipc", "csv", "tsv", "sqlite", "sqlite3", "db", "json", "jsonl",
             "ndjson", "geojson", "h5", "hdf5", "hdf", "nc", "npy", "npz", "gpx", "kml", "gpkg", "shp"},
    "image": {"jpg", "jpeg", "png", "heic", "heif", "hif", "tif", "tiff", "webp", "gif", "bmp", "avif", "jxl",
              "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "pef", "srw", "nrw", "rwl", "3fr", "iiq"},
}
RAW = {"dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "pef", "srw", "nrw", "rwl", "3fr", "iiq"}
PREVIEW_EDGE = 1568          # Claude's longest edge before it resizes; fine for every other family
MAX_MD = 1_500_000           # characters of extract.md kept on disk
EXT_DOUBLE = (".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst")


def kind_of(path: Path):
    name = path.name.lower()
    if name.endswith(EXT_DOUBLE):
        return "archive"
    ext = path.suffix.lower().lstrip(".")
    for kind, exts in KINDS.items():
        if ext in exts:
            return kind
    return None


def progress(fraction, label):
    print(json.dumps({"progress": round(max(0.0, min(1.0, fraction)), 3), "label": label}), flush=True)


def md_table(rows, header):
    """A Markdown table from rows of cells (values made single-line and short)."""
    def cell(v):
        text = "" if v is None else str(v)
        text = " ".join(text.split()).replace("|", "\\|")
        return text if len(text) <= 80 else text[:79] + "…"
    out = ["| " + " | ".join(cell(h) for h in header) + " |", "|" + "---|" * len(header)]
    out += ["| " + " | ".join(cell(v) for v in row) + " |" for row in rows]
    return "\n".join(out)


def human(n):
    for unit in ("bytes", "KB", "MB", "GB", "TB"):
        if abs(n) < 1024 or unit == "TB":
            return ("%d %s" % (n, unit)) if unit == "bytes" else ("%.1f %s" % (n, unit))
        n /= 1024.0


class Result:
    def __init__(self, path, out, kind):
        self.path, self.out, self.kind = Path(path), Path(out), kind
        self.facts = {"kind": kind, "name": self.path.name, "size": self.path.stat().st_size, "previews": [],
                      "needs_ocr": [], "problems": []}
        self.md = []
        (self.out / "previews").mkdir(parents=True, exist_ok=True)

    def preview(self, image, label, ocr=False):
        rel = str(Path(image).relative_to(self.out))
        self.facts["previews"].append({"path": rel, "label": label})
        if ocr:
            self.facts["needs_ocr"].append({"path": rel, "label": label})

    def problem(self, what, exc):
        self.facts["problems"].append("%s: %s" % (what, str(exc).splitlines()[0][:200] if str(exc) else type(exc).__name__))

    def save(self):
        body = "\n".join(self.md).strip() + "\n"
        if len(body) > MAX_MD:
            body = body[:MAX_MD] + "\n\n[Cut at %d characters. The file has more.]\n" % MAX_MD
        (self.out / "extract.md").write_text(body)
        (self.out / "facts.json").write_text(json.dumps(self.facts, indent=1, default=str))


def save_png(image, target, edge=PREVIEW_EDGE):
    """A Pillow image scaled so its long edge is at most `edge`."""
    image = image.convert("RGB")
    image.thumbnail((edge, edge))
    image.save(target, "PNG", optimize=True)
    return target


# ---------------------------------------------------------------- documents

def soffice():
    for cand in (os.environ.get("HM_SOFFICE"), shutil.which("soffice"), shutil.which("libreoffice"),
                 "/Applications/LibreOffice.app/Contents/MacOS/soffice", r"C:\Program Files\LibreOffice\program\soffice.exe"):
        if cand and Path(cand).exists():
            return cand
    return None


def convert(path, to, workdir, timeout=240):
    """LibreOffice headless conversion with a private profile (two at once otherwise fight over the lock)."""
    office = soffice()
    if not office:
        raise RuntimeError("LibreOffice (soffice) is not installed")
    profile = Path(tempfile.mkdtemp(prefix="lo-profile-"))
    try:
        subprocess.run([office, "-env:UserInstallation=" + profile.as_uri(), "--headless", "--norestore",
                        "--convert-to", to, "--outdir", str(workdir), str(path)],
                       capture_output=True, timeout=timeout, check=False)
    finally:
        shutil.rmtree(profile, ignore_errors=True)
    found = [p for p in Path(workdir).iterdir() if p.suffix.lower() == "." + to.split(":")[0].lower()]
    if not found:
        raise RuntimeError("LibreOffice could not convert it to %s" % to)
    return found[0]


def render_pdf(res, pdf, pages, label="page", scanned_ocr=True):
    """The first `pages` pages as PNG previews. Pages without a text layer are marked for OCR."""
    import pymupdf
    doc = pymupdf.open(pdf)
    count = min(pages, doc.page_count)
    for n in range(count):
        page = doc[n]
        zoom = PREVIEW_EDGE / max(page.rect.width, page.rect.height)
        pix = page.get_pixmap(matrix=pymupdf.Matrix(zoom, zoom), alpha=False)
        target = res.out / "previews" / ("%s-%03d.png" % (label, n + 1))
        pix.save(str(target))
        scanned = scanned_ocr and len(page.get_text("text").strip()) < 25
        res.preview(target, "%s %d" % (label, n + 1), ocr=scanned)
    return doc.page_count


def pdf_doc(res, pages):
    import pymupdf
    doc = pymupdf.open(res.path)
    if doc.needs_pass:
        res.facts["summary"] = "A password-protected PDF (%d pages); its text can't be read without the password." % doc.page_count
        res.md.append(res.facts["summary"])
        return
    meta = {k: v for k, v in (doc.metadata or {}).items() if v and k in ("title", "author", "subject", "creator",
                                                                          "producer", "creationDate")}
    res.facts.update(pages=doc.page_count, metadata=meta)
    scanned, tables = 0, 0
    for n, page in enumerate(doc, 1):
        text = page.get_text("text").strip()
        res.md.append("## Page %d\n" % n)
        try:
            found = page.find_tables()
            for t in found.tables:
                res.md.append(t.to_markdown())
                tables += 1
        except Exception:
            pass
        if len(text) < 25:
            scanned += 1
            res.md.append("(No text layer on this page: it is a scan or a picture. See its OCR below when rendered.)")
        else:
            res.md.append(text)
        if n % 20 == 0:
            progress(0.1 + 0.6 * n / doc.page_count, "pages")
    res.facts.update(tables=tables, scanned_pages=scanned)
    title = meta.get("title") or ""
    res.facts["summary"] = "PDF, %d page%s%s%s%s." % (
        doc.page_count, "" if doc.page_count == 1 else "s", ", %d table%s" % (tables, "" if tables == 1 else "s") if tables else "",
        ", %d without a text layer (scanned)" % scanned if scanned else "", ', titled "%s"' % title if title else "")
    progress(0.75, "page previews")
    # Scanned pages get OCR: render them all (bounded), not just the first few.
    render_pdf(res, res.path, max(pages, min(scanned, 30)) if scanned else pages)


def markitdown(path):
    from markitdown import MarkItDown
    with contextlib.redirect_stderr(io.StringIO()):
        return MarkItDown(enable_plugins=False).convert(str(path)).text_content or ""


OFFICE_TARGET = {"doc": "docx", "rtf": "docx", "odt": "docx", "pages": "docx", "wpd": "docx", "pub": "docx",
                 "ppt": "pptx", "pps": "pptx", "odp": "pptx", "key": "pptx", "odg": "pdf",
                 "xls": "xlsx", "xlsb": "xlsx", "ods": "xlsx", "numbers": "xlsx", "vsdx": "pdf"}


def office_facts(res, path):
    ext = path.suffix.lower().lstrip(".")
    if ext in ("pptx", "ppsx", "potx"):
        from pptx import Presentation
        deck = Presentation(str(path))
        titles = []
        for slide in deck.slides:
            title = slide.shapes.title.text.strip() if slide.shapes.title is not None and slide.shapes.title.has_text_frame else ""
            notes = slide.notes_slide.notes_text_frame.text.strip() if slide.has_notes_slide else ""
            titles.append({"title": title, "notes": bool(notes)})
        res.facts.update(slides=len(titles), slide_titles=[t["title"] for t in titles],
                         slides_with_notes=sum(t["notes"] for t in titles))
        named = [t["title"] for t in titles if t["title"]]
        return "Slide deck, %d slides%s" % (len(titles), ": " + "; ".join(named[:12]) if named else "")
    if ext in ("xlsx", "xlsm", "xltx"):
        import openpyxl
        wb = openpyxl.load_workbook(str(path), read_only=True, data_only=True)
        sheets = [{"name": ws.title, "rows": ws.max_row, "columns": ws.max_column} for ws in wb.worksheets]
        res.facts["sheets"] = sheets
        return "Workbook, %d sheet%s (%s)" % (len(sheets), "" if len(sheets) == 1 else "s",
                                              ", ".join("%s %sx%s" % (s["name"], s["rows"], s["columns"]) for s in sheets[:12]))
    if ext in ("docx", "docm", "dotx"):
        import docx
        d = docx.Document(str(path))
        heads = [p.text.strip() for p in d.paragraphs if p.style is not None and p.style.name.lower().startswith(("heading", "title")) and p.text.strip()]
        res.facts.update(paragraphs=len(d.paragraphs), tables=len(d.tables), headings=heads[:60])
        return "Word document, %d paragraphs, %d tables, %d headings" % (len(d.paragraphs), len(d.tables), len(heads))
    return None


def email_doc(res, pages, depth):
    import email
    from email import policy
    msg = email.message_from_bytes(res.path.read_bytes(), policy=policy.default)
    head = {k: str(msg.get(k)) for k in ("From", "To", "Cc", "Subject", "Date") if msg.get(k)}
    res.facts["headers"] = head
    res.md.append("\n".join("**%s:** %s" % kv for kv in head.items()))
    body = msg.get_body(preferencelist=("plain", "html"))
    if body is not None:
        content = body.get_content()
        if body.get_content_type() == "text/html":
            with tempfile.NamedTemporaryFile("w", suffix=".html", delete=False) as f:
                f.write(content)
            content = markitdown(f.name)
            os.unlink(f.name)
        res.md.append("\n" + content.strip())
    attachments = []
    folder = res.out / "attachments"
    for part in msg.iter_attachments():
        name = safe_name(part.get_filename() or "attachment")
        data = part.get_payload(decode=True) or b""
        attachments.append({"name": name, "type": part.get_content_type(), "size": len(data)})
        if depth < 2 and len(data) <= 50 * 1024 * 1024:
            folder.mkdir(exist_ok=True)
            (folder / name).write_bytes(data)
    res.facts["attachments"] = attachments
    if attachments:
        res.md.append("\n## Attachments\n" + "\n".join("- %s (%s, %s)" % (a["name"], a["type"], human(a["size"])) for a in attachments))
        for a in attachments:
            inner = folder / a["name"]
            if inner.exists() and kind_of(inner):
                res.md.append(nested(res, inner, depth + 1))
    res.facts["summary"] = "Email: %s, from %s, %d attachment%s." % (
        json.dumps(head.get("Subject", "(no subject)")), head.get("From", "?"), len(attachments), "" if len(attachments) == 1 else "s")


def document(res, pages, depth):
    ext = res.path.suffix.lower().lstrip(".")
    if ext == "pdf":
        return pdf_doc(res, pages)
    if ext == "eml":
        return email_doc(res, pages, depth)
    work = Path(tempfile.mkdtemp(prefix="fw-doc-"))
    try:
        source = res.path
        if ext in OFFICE_TARGET:
            progress(0.1, "converting")
            try:
                target = OFFICE_TARGET[ext]
                source = convert(res.path, target, work) if target != "pdf" else res.path
            except Exception as exc:
                res.problem("LibreOffice conversion", exc)
                if ext in ("pages", "numbers", "key"):
                    source = iwork_preview(res.path, work) or res.path
        progress(0.3, "text")
        summary = None
        try:
            summary = office_facts(res, source)
        except Exception as exc:
            res.problem("structure", exc)
        if source.suffix.lower() == ".pdf":
            sub = Result(source, res.out, "document")
            pdf_doc(sub, pages)
            res.md += sub.md
            res.facts["previews"] += sub.facts["previews"]
            res.facts["needs_ocr"] += sub.facts["needs_ocr"]
            res.facts.setdefault("pages", sub.facts.get("pages"))
            summary = summary or sub.facts.get("summary")
        else:
            text = markitdown(source)
            res.md.append(text)
            if not summary:
                words = len(text.split())
                summary = "%s document, about %d words" % (ext.upper(), words)
            progress(0.6, "previews")
            if ext not in ("epub", "msg", "ipynb") and soffice():
                try:
                    pdf = source if source.suffix.lower() == ".pdf" else convert(source, "pdf", work)
                    # Kept: a model that reads PDFs natively gets this, the document as laid out.
                    shutil.copyfile(pdf, res.out / "converted.pdf")
                    res.facts["converted_pdf"] = "converted.pdf"
                    label = "slide" if ext in ("pptx", "ppsx", "potx", "ppt", "pps", "odp", "key") else \
                        "sheet page" if ext in ("xlsx", "xlsm", "xls", "xlsb", "ods", "numbers") else "page"
                    total = render_pdf(res, pdf, pages, label=label, scanned_ocr=False)
                    res.facts.setdefault("pages", total)
                except Exception as exc:
                    res.problem("previews", exc)
        res.facts["summary"] = summary.rstrip(".") + "."
    finally:
        shutil.rmtree(work, ignore_errors=True)


def iwork_preview(path, work):
    import zipfile
    try:
        with zipfile.ZipFile(path) as z:
            names = {n.lower(): n for n in z.namelist()}
            inner = names.get("quicklook/preview.pdf") or names.get("preview.pdf")
            if inner:
                target = Path(work) / "preview.pdf"
                target.write_bytes(z.read(inner))
                return target
    except Exception:
        return None
    return None


# ---------------------------------------------------------------- archives

def safe_name(name):
    name = re.sub(r"[^\w.\- ]", "_", Path(str(name).replace("\\", "/")).name).strip(" .") or "file"
    return name[-120:]


def archive(res, pages, depth):
    """List everything; extract only readable files, bounded (count, size, total, no links, no paths outside), and
    digest those inside (two levels at most)."""
    entries = list_archive(res.path)
    total = sum(e["size"] or 0 for e in entries)
    files = [e for e in entries if not e["dir"]]
    res.facts.update(entries=len(files), unpacked_size=total)
    res.facts["summary"] = "Archive, %d file%s, %s unpacked." % (len(files), "" if len(files) == 1 else "s", human(total))
    res.md.append("## Contents (%d files, %s unpacked)\n" % (len(files), human(total)))
    res.md.append(md_table([(e["name"], human(e["size"] or 0)) for e in files[:300]], ("path", "size")))
    if len(files) > 300:
        res.md.append("\n(and %d more)" % (len(files) - 300))
    if depth >= 2:
        return
    readable = [e for e in files if kind_of(Path(e["name"])) or Path(e["name"]).suffix.lower() in TEXT_EXT]
    readable = [e for e in readable if (e["size"] or 0) <= 50 * 1024 * 1024 and not e.get("link")][:20]
    budget = 200 * 1024 * 1024
    folder = res.out / "contents"
    picked = []
    for e in readable:
        if (e["size"] or 0) > budget:
            continue
        budget -= e["size"] or 0
        picked.append(e)
    if not picked:
        return
    folder.mkdir(exist_ok=True)
    done = extract_members(res.path, [e["name"] for e in picked], folder)
    res.md.append("\n## Readable files inside (%d)\n" % len(done))
    for k, (name, path) in enumerate(done):
        progress(0.2 + 0.7 * k / max(1, len(done)), "files inside")
        if Path(name).suffix.lower() in TEXT_EXT:
            text = path.read_text(errors="replace")
            res.md.append("### %s\n\n```\n%s\n```" % (name, text[:8000] + ("\n[...]" if len(text) > 8000 else "")))
        else:
            res.md.append(nested(res, path, depth + 1, title=name))


TEXT_EXT = {".txt", ".md", ".csv", ".tsv", ".json", ".xml", ".yaml", ".yml", ".toml", ".ini", ".cfg", ".log", ".py",
            ".js", ".ts", ".html", ".css", ".sh", ".c", ".h", ".cpp", ".java", ".go", ".rs", ".rb", ".swift", ".sql",
            ".gcode", ".scad", ".srt", ".vtt"}


def list_archive(path):
    name = path.name.lower()
    import tarfile
    import zipfile
    if zipfile.is_zipfile(path):
        with zipfile.ZipFile(path) as z:
            return [{"name": i.filename, "size": i.file_size, "dir": i.is_dir(),
                     "link": (i.external_attr >> 16) & 0o170000 == 0o120000} for i in z.infolist()]
    if name.endswith((".tar", ".tgz", ".tbz", ".tbz2", ".txz") + EXT_DOUBLE) or tarfile.is_tarfile(path):
        with tarfile.open(path) as t:
            return [{"name": m.name, "size": m.size, "dir": m.isdir(), "link": m.issym() or m.islnk()} for m in t.getmembers()]
    seven = shutil.which("7zz") or shutil.which("7z") or shutil.which("7za")
    if seven:
        out = subprocess.run([seven, "l", "-slt", "-ba", str(path)], capture_output=True, text=True, timeout=120).stdout
        entries, cur = [], {}
        for line in out.splitlines() + [""]:
            if not line.strip():
                if "Path" in cur:
                    entries.append({"name": cur["Path"], "size": int(cur.get("Size") or 0),
                                    "dir": cur.get("Folder") == "+" or "D" in cur.get("Attributes", "")[:1],
                                    "link": "l" in cur.get("Attributes", "").lower()[:12] and "symlink" in cur.get("Attributes", "").lower()})
                cur = {}
                continue
            k, _, v = line.partition(" = ")
            cur[k.strip()] = v.strip()
        if entries:
            return entries
    if name.endswith(".7z"):
        import py7zr
        with py7zr.SevenZipFile(path) as z:
            return [{"name": i.filename, "size": i.uncompressed, "dir": i.is_directory, "link": i.is_symlink} for i in z.list()]
    if name.endswith(".gz"):
        import gzip
        with gzip.open(path) as g:
            size = sum(len(c) for c in iter(lambda: g.read(1 << 20), b""))
        return [{"name": path.name[:-3], "size": size, "dir": False, "link": False}]
    raise RuntimeError("no tool here can read this archive (install 7-Zip)")


def extract_members(path, names, folder):
    """[(member name, extracted path)], each written under a flat safe name so nothing escapes the folder."""
    import tarfile
    import zipfile
    out, used = [], set()

    def target_for(name):
        base = safe_name(name)
        stem, ext = os.path.splitext(base)
        n, candidate = 1, base
        while candidate in used:
            n += 1
            candidate = "%s-%d%s" % (stem, n, ext)
        used.add(candidate)
        return folder / candidate

    if zipfile.is_zipfile(path):
        with zipfile.ZipFile(path) as z:
            for name in names:
                target = target_for(name)
                with z.open(name) as src, open(target, "wb") as dst:
                    shutil.copyfileobj(src, dst, 1 << 20)
                out.append((name, target))
        return out
    try:
        with tarfile.open(path) as t:
            for name in names:
                member = t.getmember(name)
                src = t.extractfile(member)
                if src is None:
                    continue
                target = target_for(name)
                with src, open(target, "wb") as dst:
                    shutil.copyfileobj(src, dst, 1 << 20)
                out.append((name, target))
        return out
    except tarfile.TarError:
        pass
    seven = shutil.which("7zz") or shutil.which("7z") or shutil.which("7za")
    if path.name.lower().endswith(".gz") and not seven:
        import gzip
        target = target_for(names[0])
        with gzip.open(path) as src, open(target, "wb") as dst:
            shutil.copyfileobj(src, dst, 1 << 20)
        return [(names[0], target)]
    if seven:
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run([seven, "x", "-y", "-snl-", "-o" + tmp, str(path), *names], capture_output=True, timeout=600)
            root = Path(tmp).resolve()
            for name in names:
                found = (root / name).resolve()
                if root in found.parents and found.is_file() and not found.is_symlink():
                    target = target_for(name)
                    shutil.move(str(found), target)
                    out.append((name, target))
    return out


def nested(res, inner, depth, title=None):
    """A file found inside an archive or an email, digested in place: its summary and the start of its text."""
    kind = kind_of(inner)
    title = title or inner.name
    if kind is None:
        return "### %s\n\n(%s; not a kind this digest reads)" % (title, human(inner.stat().st_size))
    sub_out = res.out / "inner" / safe_name(title)
    sub_out.mkdir(parents=True, exist_ok=True)
    try:
        sub = run(inner, sub_out, kind, pages=2, depth=depth)
        text = (sub_out / "extract.md").read_text()
        return "### %s\n\n%s\n\n%s" % (title, sub.facts.get("summary", ""), text[:8000] + ("\n[...]" if len(text) > 8000 else ""))
    except Exception as exc:
        return "### %s\n\n(could not be read: %s)" % (title, str(exc)[:200])


# ---------------------------------------------------------------- 3D and CAD

FREECAD = r"""
import json, sys
import FreeCAD, Part, Mesh
shape = Part.Shape()
shape.read(sys.argv[1])
bb = shape.BoundBox
out = {"solids": len(shape.Solids), "faces": len(shape.Faces), "edges": len(shape.Edges),
       "volume": shape.Volume if shape.Solids else None, "area": shape.Area,
       "size": [bb.XLength, bb.YLength, bb.ZLength], "min": [bb.XMin, bb.YMin, bb.ZMin], "max": [bb.XMax, bb.YMax, bb.ZMax]}
mesh = Mesh.Mesh(shape.tessellate(max(bb.DiagonalLength / 400.0, 0.01)))
mesh.write(sys.argv[2])
open(sys.argv[3], "w").write(json.dumps(out))
"""


def freecad_cmd():
    for cand in (os.environ.get("HM_FREECADCMD"), shutil.which("freecadcmd"), shutil.which("FreeCADCmd"),
                 "/Applications/FreeCAD.app/Contents/Resources/bin/freecadcmd",
                 r"C:\Program Files\FreeCAD 1.0\bin\FreeCADCmd.exe", r"C:\Program Files\FreeCAD 1.1\bin\FreeCADCmd.exe"):
        if cand and Path(cand).exists():
            return cand
    return None


def render_3d(res, mesh_path, label="3D render"):
    """f3d when installed (real shading, headless), else a matplotlib projection of the mesh."""
    target = res.out / "previews" / "render.png"
    f3d = shutil.which("f3d")
    if f3d:
        subprocess.run([f3d, str(mesh_path), "--output", str(target), "--resolution", "1200,900", "--up", "+Z",
                        "--camera-direction", "-1,-1,-0.8", "--edges", "--grid"], capture_output=True, timeout=120)
        if target.is_file() and target.stat().st_size:
            res.preview(target, label)
            return
    import trimesh
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    from mpl_toolkits.mplot3d.art3d import Poly3DCollection
    mesh = trimesh.load(mesh_path, force="mesh")
    if len(mesh.faces) > 40000:
        mesh = mesh.simplify_quadric_decimation(face_count=40000) if hasattr(mesh, "simplify_quadric_decimation") else mesh
    fig = plt.figure(figsize=(8, 6), dpi=150)
    ax = fig.add_subplot(projection="3d")
    ax.add_collection3d(Poly3DCollection(mesh.triangles, facecolor="#9db4d0", edgecolor="#2b3a4a", linewidths=0.05))
    lo, hi = mesh.bounds
    span = (hi - lo).max() / 2
    mid = (hi + lo) / 2
    for axis, m in zip((ax.set_xlim, ax.set_ylim, ax.set_zlim), mid):
        axis(m - span, m + span)
    ax.view_init(25, -60)
    fig.savefig(target, bbox_inches="tight")
    plt.close(fig)
    res.preview(target, label)


def model3d(res, pages, depth):
    ext = res.path.suffix.lower().lstrip(".")
    if ext == "dxf":
        return dxf_doc(res)
    mesh_path = res.path
    if ext in ("step", "stp", "iges", "igs"):
        cmd = freecad_cmd()
        if not cmd:
            raise RuntimeError("FreeCAD (freecadcmd) is needed to read STEP and IGES")
        with tempfile.TemporaryDirectory() as tmp:
            script, stl, facts = Path(tmp) / "read.py", Path(tmp) / "mesh.stl", Path(tmp) / "facts.json"
            script.write_text(FREECAD)
            subprocess.run([cmd, str(script), str(res.path), str(stl), str(facts)], capture_output=True, timeout=600)
            if not facts.exists():
                # freecadcmd runs a script given as the first argument but passes extra arguments on its own way.
                env = dict(os.environ, HM_ARGS=json.dumps([str(res.path), str(stl), str(facts)]))
                wrapped = Path(tmp) / "wrapped.py"
                wrapped.write_text("import json, os, sys\nsys.argv = ['x'] + json.loads(os.environ['HM_ARGS'])\n" + FREECAD)
                subprocess.run([cmd, str(wrapped)], capture_output=True, timeout=600, env=env)
            cad = json.loads(facts.read_text())
            res.facts.update(cad=cad)
            size = cad["size"]
            res.facts["summary"] = ("CAD model (%s), %d solid%s, %.2f x %.2f x %.2f mm%s." % (
                ext.upper(), cad["solids"], "" if cad["solids"] == 1 else "s", *size,
                ", volume %.1f mm^3" % cad["volume"] if cad.get("volume") else ""))
            res.md.append(md_table([("size (mm)", "%.3f x %.3f x %.3f" % tuple(size)), ("solids", cad["solids"]),
                                    ("faces", cad["faces"]), ("volume (mm^3)", cad.get("volume")),
                                    ("surface area (mm^2)", round(cad["area"], 3))], ("fact", "value")))
            render_3d(res, stl)
        return
    import trimesh
    loaded = trimesh.load(str(res.path))
    scene = loaded if isinstance(loaded, trimesh.Scene) else trimesh.Scene(loaded)
    meshes = [g for g in scene.dump() if isinstance(g, trimesh.Trimesh)] if hasattr(scene, "dump") else []
    mesh = trimesh.util.concatenate(meshes) if meshes else None
    if mesh is None or mesh.is_empty:
        raise RuntimeError("no geometry found")
    lo, hi = mesh.bounds
    size = hi - lo
    bodies = len(mesh.split(only_watertight=False)) if len(mesh.faces) < 500000 else None
    volume = float(mesh.volume) if mesh.is_watertight else None
    units = getattr(loaded, "units", None)
    res.facts.update(size=[float(x) for x in size], min=[float(x) for x in lo], max=[float(x) for x in hi],
                     faces=int(len(mesh.faces)), vertices=int(len(mesh.vertices)), watertight=bool(mesh.is_watertight),
                     volume=volume, area=float(mesh.area), bodies=bodies, objects=len(meshes), units=units)
    unit = {"millimeter": "mm", "millimeters": "mm", "meter": "m", "meters": "m", "centimeter": "cm",
            "centimeters": "cm", "inch": "in", "inches": "in"}.get(str(units).lower(), units) if units else (
        "mm" if ext in ("stl", "3mf", "obj", "ply", "off") else "units")
    res.facts["summary"] = "3D model (%s), %.2f x %.2f x %.2f %s, %d triangles, %s%s." % (
        ext.upper(), *size, unit, len(mesh.faces), "watertight" if mesh.is_watertight else "not watertight (open edges)",
        ", volume %.1f %s^3" % (volume, unit) if volume else "")
    rows = [("size (%s)" % unit, "%.3f x %.3f x %.3f" % tuple(size)), ("bounds min", "%.3f, %.3f, %.3f" % tuple(lo)),
            ("bounds max", "%.3f, %.3f, %.3f" % tuple(hi)), ("triangles", len(mesh.faces)), ("vertices", len(mesh.vertices)),
            ("watertight", mesh.is_watertight), ("volume (%s^3)" % unit, round(volume, 3) if volume else "n/a (not closed)"),
            ("surface area (%s^2)" % unit, round(float(mesh.area), 3)), ("separate bodies", bodies), ("objects", len(meshes))]
    if ext == "3mf":
        rows.append(("note", "3MF stores millimetres; plates and print settings may hold more than the mesh"))
    res.md.append(md_table(rows, ("fact", "value")))
    if ext in ("glb", "gltf", "3mf", "obj") and len(meshes) > 1:
        with tempfile.NamedTemporaryFile(suffix=".stl", delete=False) as f:
            mesh.export(f.name)
        try:
            render_3d(res, res.path if shutil.which("f3d") else f.name)
        finally:
            os.unlink(f.name)
    else:
        render_3d(res, res.path)


def dxf_doc(res):
    import ezdxf
    from ezdxf import bbox
    doc = ezdxf.readfile(str(res.path))
    msp = doc.modelspace()
    counts = {}
    for e in msp:
        counts[e.dxftype()] = counts.get(e.dxftype(), 0) + 1
    ext = bbox.extents(msp)
    units = {0: "unitless", 1: "inches", 2: "feet", 4: "mm", 5: "cm", 6: "m"}.get(doc.header.get("$INSUNITS", 0), "units")
    layers = [l.dxf.name for l in doc.layers]
    size = (ext.size.x, ext.size.y) if ext.has_data else (0, 0)
    texts = [e.dxf.text for e in msp.query("TEXT")][:40] + [e.text for e in msp.query("MTEXT")][:20]
    res.facts.update(units=units, size=list(size), entities=counts, layers=layers, version=doc.dxfversion)
    res.facts["summary"] = "2D drawing (DXF %s), %.2f x %.2f %s, %d entities on %d layers." % (
        doc.dxfversion, size[0], size[1], units, sum(counts.values()), len(layers))
    res.md.append(md_table(sorted(counts.items(), key=lambda kv: -kv[1]), ("entity", "count")))
    res.md.append("\nLayers: " + ", ".join(layers[:60]))
    if texts:
        res.md.append("\nText in the drawing:\n" + "\n".join("- " + str(t) for t in texts))
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        from ezdxf.addons.drawing import Frontend, RenderContext
        from ezdxf.addons.drawing.matplotlib import MatplotlibBackend
        fig = plt.figure(figsize=(10, 7), dpi=150)
        ax = fig.add_axes([0, 0, 1, 1])
        Frontend(RenderContext(doc), MatplotlibBackend(ax)).draw_layout(msp)
        target = res.out / "previews" / "drawing.png"
        fig.savefig(target, facecolor="white")
        plt.close(fig)
        res.preview(target, "drawing")
    except Exception as exc:
        res.problem("drawing preview", exc)


# ---------------------------------------------------------------- biology and chemistry

def n50(lengths):
    total, run = sum(lengths), 0
    for length in sorted(lengths, reverse=True):
        run += length
        if run >= total / 2:
            return length
    return 0


def bio(res, pages, depth):
    ext = res.path.suffix.lower().lstrip(".")
    if ext in ("fasta", "fa", "fna", "faa", "ffn", "frn", "fastq", "fq"):
        return sequences(res, "fastq" if ext in ("fastq", "fq") else "fasta")
    if ext in ("gb", "gbk", "genbank", "gbff"):
        return genbank(res)
    if ext in ("pdb", "cif", "mmcif", "ent"):
        return structure(res)
    if ext in ("bam", "sam", "cram"):
        return alignments(res)
    if ext in ("vcf", "bcf"):
        return variants(res)
    if ext == "h5ad":
        return anndata_file(res)
    if ext in ("sdf", "mol", "mol2", "smi", "smiles"):
        return molecules(res, ext)
    if ext in ("dcm", "dicom"):
        return dicom(res)


def sequences(res, fmt):
    from Bio import SeqIO
    lengths, gc, at, first, quals, protein = [], 0, 0, [], [], False
    for n, rec in enumerate(SeqIO.parse(str(res.path), fmt)):
        if n >= 2_000_000:
            break
        seq = str(rec.seq).upper()
        lengths.append(len(seq))
        if n < 2000 and set(seq) - set("ACGTUN-"):
            protein = protein or len(set(seq) - set("ACGTUNRYKMSWBDHV-*")) > 0
        if not protein:
            gc += seq.count("G") + seq.count("C")
            at += seq.count("A") + seq.count("T") + seq.count("U")
        if fmt == "fastq" and n < 10000:
            q = rec.letter_annotations.get("phred_quality") or []
            if q:
                quals.append(sum(q) / len(q))
        if len(first) < 10:
            first.append((rec.id, len(seq), rec.description[:60]))
    if not lengths:
        raise RuntimeError("no sequences found")
    kind = "protein" if protein else "nucleotide"
    stats = {"records": len(lengths), "total_length": sum(lengths), "min": min(lengths), "max": max(lengths),
             "mean": round(sum(lengths) / len(lengths), 1), "n50": n50(lengths), "type": kind}
    if not protein and gc + at:
        stats["gc_percent"] = round(100 * gc / (gc + at), 2)
    if quals:
        stats["mean_quality_first_10k"] = round(sum(quals) / len(quals), 2)
    res.facts.update(stats)
    res.facts["summary"] = "%s %s sequences: %d records, %d residues in all, lengths %d to %d (N50 %d)%s." % (
        fmt.upper(), kind, stats["records"], stats["total_length"], stats["min"], stats["max"], stats["n50"],
        ", GC %.1f%%" % stats["gc_percent"] if "gc_percent" in stats else "")
    res.md.append(md_table(stats.items(), ("statistic", "value")))
    res.md.append("\nFirst records:\n" + md_table(first, ("id", "length", "description")))


def genbank(res):
    from Bio import SeqIO
    rows, features = [], {}
    for rec in SeqIO.parse(str(res.path), "genbank"):
        rows.append((rec.id, len(rec.seq), rec.annotations.get("organism", ""), rec.description[:70]))
        for f in rec.features:
            features[f.type] = features.get(f.type, 0) + 1
    res.facts.update(records=len(rows), features=features)
    res.facts["summary"] = "GenBank, %d record%s, %d bp in all; features: %s." % (
        len(rows), "" if len(rows) == 1 else "s", sum(r[1] for r in rows),
        ", ".join("%s %d" % kv for kv in sorted(features.items(), key=lambda kv: -kv[1])[:8]))
    res.md.append(md_table(rows[:50], ("id", "length", "organism", "description")))
    res.md.append("\n" + md_table(sorted(features.items(), key=lambda kv: -kv[1]), ("feature", "count")))


def structure(res):
    import gemmi
    st = gemmi.read_structure(str(res.path))
    st.setup_entities()
    chains = []
    for ch in st[0]:
        poly = ch.get_polymer()
        chains.append((ch.name, len(ch), len(poly), str(poly.check_polymer_type()).split(".")[-1],
                       gemmi.one_letter_code([r.name for r in poly])[:60]))
    ligands = sorted({r.name for ch in st[0] for r in ch if r.het_flag == "H" and r.name not in ("HOH", "WAT")})
    atoms = sum(len(r) for ch in st[0] for r in ch)
    title = st.info["_struct.title"] if "_struct.title" in st.info else ""
    res.facts.update(models=len(st), chains=len(chains), atoms=atoms, resolution=st.resolution or None,
                     spacegroup=st.spacegroup_hm, ligands=ligands, title=title)
    res.facts["summary"] = "Macromolecular structure%s: %d model%s, %d chain%s, %d atoms%s%s." % (
        " %s" % json.dumps(title) if title else "", len(st), "" if len(st) == 1 else "s", len(chains),
        "" if len(chains) == 1 else "s", atoms, ", resolution %.2f A" % st.resolution if st.resolution else "",
        ", ligands " + ", ".join(ligands[:10]) if ligands else "")
    res.md.append(md_table(chains, ("chain", "residues", "polymer residues", "type", "sequence (start)")))


def alignments(res):
    import pysam
    mode = {"bam": "rb", "cram": "rc", "sam": "r"}[res.path.suffix.lower().lstrip(".")]
    with pysam.AlignmentFile(str(res.path), mode, check_sq=False) as f:
        header = f.header.to_dict()
        refs = list(zip(f.references, f.lengths))
        n = mapped = mapq = length = 0
        for read in f.head(100000):
            n += 1
            length += read.query_length or 0
            if not read.is_unmapped:
                mapped += 1
                mapq += read.mapping_quality
    programs = [p.get("ID") for p in header.get("PG", [])]
    groups = [g.get("ID") for g in header.get("RG", [])]
    res.facts.update(references=len(refs), read_groups=groups, programs=programs, sampled_reads=n,
                     mapped_fraction=round(mapped / n, 4) if n else None, sort_order=header.get("HD", {}).get("SO"))
    res.facts["summary"] = "%s alignments: %d reference sequences, sorted %s; of the first %d reads %.1f%% map (mean MAPQ %.1f, mean length %.0f)." % (
        res.path.suffix[1:].upper(), len(refs), header.get("HD", {}).get("SO", "?"), n, 100 * mapped / n if n else 0,
        mapq / mapped if mapped else 0, length / n if n else 0)
    res.md.append(md_table(refs[:40], ("reference", "length")))
    res.md.append("\nRead groups: %s\nPrograms: %s" % (", ".join(map(str, groups)) or "none", ", ".join(map(str, programs)) or "none"))


def variants(res):
    import pysam
    with pysam.VariantFile(str(res.path)) as f:
        samples = list(f.header.samples)
        contigs = list(f.header.contigs)
        info, fmt = list(f.header.info), list(f.header.formats)
        n = snv = indel = 0
        first = []
        for rec in f:
            n += 1
            alts = rec.alts or ()
            if all(len(a) == len(rec.ref) == 1 for a in alts):
                snv += 1
            else:
                indel += 1
            if len(first) < 10:
                first.append((rec.contig, rec.pos, rec.ref, ",".join(alts), rec.qual, ";".join(rec.filter.keys()) or "."))
            if n >= 2_000_000:
                break
    res.facts.update(samples=len(samples), sample_names=samples[:50], contigs=len(contigs), records=n, snvs=snv,
                     indels_or_other=indel, info_fields=info, format_fields=fmt)
    res.facts["summary"] = "Variant calls: %d records (%d SNVs, %d indels or other), %d sample%s, %d contigs." % (
        n, snv, indel, len(samples), "" if len(samples) == 1 else "s", len(contigs))
    res.md.append("Samples: %s\nINFO fields: %s\nFORMAT fields: %s\n" % (", ".join(samples[:50]) or "none",
                                                                        ", ".join(info), ", ".join(fmt)))
    res.md.append(md_table(first, ("contig", "pos", "ref", "alt", "qual", "filter")))


def anndata_file(res):
    import anndata
    ad = anndata.read_h5ad(str(res.path), backed="r")
    obs_cols = []
    for col in list(ad.obs.columns)[:40]:
        series = ad.obs[col]
        top = ""
        if str(series.dtype) in ("category", "object"):
            counts = series.value_counts().head(5)
            top = ", ".join("%s (%d)" % kv for kv in counts.items())
        obs_cols.append((col, str(series.dtype), top))
    layers = [k for k in ad.layers.keys() if k]  # backed mode reports a phantom None layer
    res.facts.update(n_obs=ad.n_obs, n_vars=ad.n_vars, obs=list(ad.obs.columns), var=list(ad.var.columns),
                     layers=layers, obsm=list(ad.obsm.keys()), uns=list(ad.uns.keys()))
    res.facts["summary"] = "AnnData: %d observations (cells) x %d variables (genes); layers %s; embeddings %s." % (
        ad.n_obs, ad.n_vars, ", ".join(layers) or "none", ", ".join(ad.obsm.keys()) or "none")
    res.md.append(md_table(obs_cols, ("obs column", "type", "most common")))
    res.md.append("\nvar columns: %s\nuns keys: %s\nfirst genes: %s" % (", ".join(ad.var.columns) or "none",
                                                                       ", ".join(ad.uns.keys()) or "none",
                                                                       ", ".join(map(str, ad.var_names[:20]))))


def molecules(res, ext):
    from rdkit import Chem, RDLogger
    from rdkit.Chem import Descriptors, Draw, rdMolDescriptors
    RDLogger.DisableLog("rdApp.*")
    if ext in ("smi", "smiles"):
        mols = [Chem.MolFromSmiles(line.split()[0]) for line in res.path.read_text().splitlines() if line.strip()
                and not line.startswith("#")][:100000]
    elif ext == "mol2":
        mols = [Chem.MolFromMol2File(str(res.path))]
    elif ext == "mol":
        mols = [Chem.MolFromMolFile(str(res.path))]
    else:
        mols = [m for m in Chem.SDMolSupplier(str(res.path))][:100000]
    good = [m for m in mols if m is not None]
    rows = [(m.GetProp("_Name") if m.HasProp("_Name") else "", rdMolDescriptors.CalcMolFormula(m),
             round(Descriptors.MolWt(m), 2), round(Descriptors.MolLogP(m), 2), Descriptors.NumHDonors(m),
             Descriptors.NumHAcceptors(m), Chem.MolToSmiles(m)) for m in good[:25]]
    res.facts.update(molecules=len(mols), parsed=len(good))
    res.facts["summary"] = "%d molecule%s (%d parsed)%s." % (len(mols), "" if len(mols) == 1 else "s", len(good),
                                                           "; first: %s, %s g/mol" % (rows[0][1], rows[0][2]) if rows else "")
    res.md.append(md_table(rows, ("name", "formula", "MW", "logP", "HBD", "HBA", "SMILES")))
    if good:
        img = Draw.MolsToGridImage(good[:9], molsPerRow=3, subImgSize=(400, 400),
                                   legends=[r[1] for r in rows[:9]])
        target = res.out / "previews" / "molecules.png"
        img.save(str(target))
        res.preview(target, "structures")


PHI = ("PatientName", "PatientID", "PatientBirthDate", "PatientAddress", "PatientTelephoneNumbers",
       "OtherPatientIDs", "ReferringPhysicianName", "InstitutionAddress", "AccessionNumber")


def dicom(res):
    import pydicom
    ds = pydicom.dcmread(str(res.path))
    keep = ("Modality", "StudyDescription", "SeriesDescription", "BodyPartExamined", "Manufacturer",
            "ManufacturerModelName", "Rows", "Columns", "NumberOfFrames", "PixelSpacing", "SliceThickness",
            "StudyDate", "PhotometricInterpretation", "BitsStored")
    facts = {k: str(getattr(ds, k)) for k in keep if hasattr(ds, k)}
    hidden = [k for k in PHI if getattr(ds, k, None)]
    res.facts.update(dicom=facts, identifiers_present=hidden)
    res.facts["summary"] = "DICOM %s image, %sx%s%s. Patient identifiers are present and not shown (%s)." % (
        facts.get("Modality", "?"), facts.get("Columns", "?"), facts.get("Rows", "?"),
        ", %s frames" % facts["NumberOfFrames"] if "NumberOfFrames" in facts else "", ", ".join(hidden) or "none")
    if not hidden:
        res.facts["summary"] = res.facts["summary"].replace(" Patient identifiers are present and not shown (none).", "")
    res.md.append(md_table(facts.items(), ("tag", "value")))
    try:
        import numpy as np
        from PIL import Image
        from pydicom.pixels import apply_voi_lut
        arr = ds.pixel_array
        if arr.ndim == 3 and arr.shape[-1] not in (3, 4):
            arr = arr[arr.shape[0] // 2]
        arr = apply_voi_lut(arr, ds) if arr.ndim == 2 else arr
        arr = arr.astype("float64")
        lo, hi = np.percentile(arr, (0.5, 99.5))
        arr = np.clip((arr - lo) / max(hi - lo, 1e-9) * 255, 0, 255).astype("uint8")
        if getattr(ds, "PhotometricInterpretation", "") == "MONOCHROME1":
            arr = 255 - arr
        target = res.out / "previews" / "image.png"
        save_png(Image.fromarray(arr), target)
        res.preview(target, "image (windowed)")
    except Exception as exc:
        res.problem("pixel data", exc)


# ---------------------------------------------------------------- data

def duck_sample(res, relation, label):
    import duckdb
    con = duckdb.connect()
    # execute() returns results; a relation from sql() keeps none in current DuckDB.
    described = con.execute("describe (%s)" % relation).fetchall()
    cols = [(r[0], str(r[1])) for r in described]
    rows = con.execute("select count(*) from (%s)" % relation).fetchone()[0]
    sample = con.execute("select * from (%s) limit 10" % relation).fetchall()
    res.facts.update(rows=rows, columns=[c for c, _ in cols], types=dict(cols))
    res.md.append("## Schema (%d rows, %d columns)\n" % (rows, len(cols)))
    res.md.append(md_table(cols, ("column", "type")))
    res.md.append("\n## First rows\n")
    res.md.append(md_table(sample, [c for c, _ in cols]))
    try:
        summary = con.execute("summarize (%s)" % relation).fetchall()
        res.md.append("\n## Column statistics\n")
        res.md.append(md_table([(r[0], r[1], r[2], r[3], r[4], r[8] if len(r) > 8 else "") for r in summary],
                               ("column", "type", "min", "max", "distinct (approx)", "nulls %")))
    except Exception:
        pass
    res.facts["summary"] = "%s, %d rows x %d columns (%s)." % (label, rows, len(cols), ", ".join(c for c, _ in cols[:12]))


def data(res, pages, depth):
    ext = res.path.suffix.lower().lstrip(".")
    q = str(res.path).replace("'", "''")
    if ext in ("parquet", "pq"):
        import pyarrow.parquet as pq
        meta = pq.ParquetFile(str(res.path)).metadata
        res.facts.update(row_groups=meta.num_row_groups, created_by=meta.created_by)
        return duck_sample(res, "select * from read_parquet('%s')" % q, "Parquet table")
    if ext in ("feather", "arrow", "ipc"):
        import pyarrow.feather as feather
        table = feather.read_table(str(res.path))
        import duckdb
        con = duckdb.connect()
        con.register("t", table)
        res.facts.update(rows=table.num_rows, columns=table.column_names)
        res.facts["summary"] = "Arrow table, %d rows x %d columns." % (table.num_rows, table.num_columns)
        res.md.append(md_table([(f.name, str(f.type)) for f in table.schema], ("column", "type")))
        res.md.append("\n" + md_table(con.execute("select * from t limit 10").fetchall(), table.column_names))
        return
    if ext in ("csv", "tsv"):
        return duck_sample(res, "select * from read_csv_auto('%s', sample_size=20000)" % q, ext.upper() + " table")
    if ext in ("sqlite", "sqlite3", "db"):
        return sqlite_file(res)
    if ext in ("json", "jsonl", "ndjson", "geojson") and not (ext == "geojson"):
        return json_file(res, ext)
    if ext in ("h5", "hdf5", "hdf", "nc"):
        return hdf5(res)
    if ext in ("npy", "npz"):
        return numpy_file(res, ext)
    if ext == "gpx":
        return gpx_file(res)
    return geo_file(res)


def sqlite_file(res):
    import sqlite3
    con = sqlite3.connect(res.path.resolve().as_uri() + "?mode=ro&immutable=1", uri=True)
    tables = con.execute("select name, type from sqlite_master where type in ('table','view') and name not like 'sqlite_%' order by name").fetchall()
    res.facts["tables"] = []
    for name, kind in tables[:40]:
        cols = con.execute('pragma table_info("%s")' % name.replace('"', '""')).fetchall()
        try:
            count = con.execute('select count(*) from "%s"' % name.replace('"', '""')).fetchone()[0]
        except sqlite3.Error:
            count = None
        sample = con.execute('select * from "%s" limit 5' % name.replace('"', '""')).fetchall()
        res.facts["tables"].append({"name": name, "kind": kind, "rows": count, "columns": [c[1] for c in cols]})
        res.md.append("## %s %s (%s rows)\n" % (kind, name, count))
        res.md.append(md_table([(c[1], c[2], "pk" if c[5] else "") for c in cols], ("column", "type", "key")))
        if sample:
            res.md.append("\n" + md_table(sample, [c[1] for c in cols]))
    res.facts["summary"] = "SQLite database, %d tables and views: %s." % (
        len(tables), ", ".join("%s (%s rows)" % (t["name"], t["rows"]) for t in res.facts["tables"][:12]))


def shape_of(value, depth=0):
    if isinstance(value, dict):
        if depth >= 3:
            return "object (%d keys)" % len(value)
        return {k: shape_of(v, depth + 1) for k, v in list(value.items())[:40]}
    if isinstance(value, list):
        if not value:
            return "empty list"
        return ["list of %d" % len(value), shape_of(value[0], depth + 1)]
    return type(value).__name__


def json_file(res, ext):
    size = res.path.stat().st_size
    if ext in ("jsonl", "ndjson"):
        rows, keys, count = [], {}, 0
        with open(res.path, errors="replace") as f:
            for line in f:
                if not line.strip():
                    continue
                count += 1
                if count <= 1000:
                    try:
                        obj = json.loads(line)
                    except ValueError:
                        continue
                    if len(rows) < 3:
                        rows.append(obj)
                    if isinstance(obj, dict):
                        for k, v in obj.items():
                            keys.setdefault(k, type(v).__name__)
        res.facts.update(records=count, keys=keys)
        res.facts["summary"] = "JSON Lines, %d records; fields %s." % (count, ", ".join(list(keys)[:15]))
        res.md.append(md_table(keys.items(), ("field", "type (first seen)")))
        res.md.append("\nFirst records:\n```json\n%s\n```" % "\n".join(json.dumps(r)[:2000] for r in rows))
        return
    if size > 300 * 1024 * 1024:
        res.facts["summary"] = "JSON, %s: too large to parse here; read it with duckdb's read_json or jq." % human(size)
        res.md.append(res.facts["summary"])
        return
    obj = json.loads(res.path.read_text(errors="replace"))
    shape = shape_of(obj)
    res.facts["structure"] = shape
    if isinstance(obj, list) and obj and isinstance(obj[0], dict):
        keys = {}
        for item in obj[:1000]:
            if isinstance(item, dict):
                for k, v in item.items():
                    keys.setdefault(k, type(v).__name__)
        res.facts["summary"] = "JSON array of %d objects; fields %s." % (len(obj), ", ".join(list(keys)[:15]))
        res.md.append(md_table(keys.items(), ("field", "type")))
        res.md.append("\nFirst items:\n```json\n%s\n```" % json.dumps(obj[:3], indent=1)[:6000])
    else:
        res.facts["summary"] = "JSON %s%s." % (type(obj).__name__, " with keys %s" % ", ".join(list(obj)[:15]) if isinstance(obj, dict) else "")
        res.md.append("Structure:\n```json\n%s\n```" % json.dumps(shape, indent=1)[:8000])
        res.md.append("\nStart of the file:\n```json\n%s\n```" % json.dumps(obj, indent=1)[:6000])


def hdf5(res):
    import h5py
    rows = []
    with h5py.File(str(res.path), "r") as f:
        def visit(name, node):
            if len(rows) >= 300:
                return
            if isinstance(node, h5py.Dataset):
                rows.append((name, "dataset", str(node.shape), str(node.dtype), ", ".join(list(node.attrs)[:5])))
            else:
                rows.append((name, "group", "", "", ", ".join(list(node.attrs)[:5])))
        f.visititems(visit)
        attrs = {k: str(v)[:100] for k, v in list(f.attrs.items())[:20]}
    datasets = [r for r in rows if r[1] == "dataset"]
    res.facts.update(nodes=len(rows), datasets=len(datasets), attributes=attrs)
    res.facts["summary"] = "HDF5 file, %d datasets in %d groups." % (len(datasets), len(rows) - len(datasets))
    res.md.append(md_table(rows, ("path", "kind", "shape", "dtype", "attributes")))


def numpy_file(res, ext):
    import numpy as np
    arrays = dict(np.load(str(res.path), allow_pickle=False)) if ext == "npz" else {"array": np.load(str(res.path), allow_pickle=False, mmap_mode="r")}
    rows = []
    for name, a in arrays.items():
        stats = ""
        if a.dtype.kind in "iuf" and a.size:
            sample = np.asarray(a).ravel()[:5_000_000]
            stats = "min %.4g, max %.4g, mean %.4g" % (sample.min(), sample.max(), sample.mean())
        rows.append((name, str(a.shape), str(a.dtype), stats))
    res.facts["arrays"] = [r[:3] for r in rows]
    res.facts["summary"] = "NumPy %s: %s." % (ext, "; ".join("%s %s %s" % r[:3] for r in rows[:8]))
    res.md.append(md_table(rows, ("array", "shape", "dtype", "values")))


def gpx_file(res):
    import gpxpy
    g = gpxpy.parse(res.path.read_text(errors="replace"))
    dist = g.length_3d() or g.length_2d() or 0
    moving = g.get_moving_data()
    up = g.get_uphill_downhill()
    bounds = g.get_bounds()
    times = g.get_time_bounds()
    points = g.get_points_no()
    res.facts.update(tracks=len(g.tracks), routes=len(g.routes), waypoints=len(g.waypoints), points=points,
                     distance_m=round(dist, 1), uphill_m=round(up.uphill or 0, 1), downhill_m=round(up.downhill or 0, 1),
                     start=str(times.start_time), end=str(times.end_time))
    res.facts["summary"] = "GPS track: %.2f km, %d points, +%dm/-%dm%s." % (
        dist / 1000, points, up.uphill or 0, up.downhill or 0,
        ", %s to %s" % (times.start_time, times.end_time) if times.start_time else "")
    rows = [("distance", "%.2f km" % (dist / 1000)), ("moving time", "%.0f min" % ((moving.moving_time or 0) / 60) if moving else "?"),
            ("climb", "%.0f m" % (up.uphill or 0)), ("descent", "%.0f m" % (up.downhill or 0)),
            ("bounds", "%s,%s to %s,%s" % (bounds.min_latitude, bounds.min_longitude, bounds.max_latitude, bounds.max_longitude) if bounds else "")]
    res.md.append(md_table(rows, ("fact", "value")))
    if g.waypoints:
        res.md.append("\n" + md_table([(w.name, w.latitude, w.longitude) for w in g.waypoints[:50]], ("waypoint", "lat", "lon")))
    plot_points(res, [(p.longitude, p.latitude) for t in g.tracks for s in t.segments for p in s.points] +
                [(p.longitude, p.latitude) for r in g.routes for p in r.points])


def plot_points(res, xy):
    if len(xy) < 2:
        return
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    fig, ax = plt.subplots(figsize=(8, 8), dpi=120)
    ax.plot([p[0] for p in xy], [p[1] for p in xy], "-", lw=1.5)
    ax.set_aspect("equal", adjustable="datalim")
    ax.set_xlabel("longitude")
    ax.set_ylabel("latitude")
    target = res.out / "previews" / "map.png"
    fig.savefig(target, bbox_inches="tight")
    plt.close(fig)
    res.preview(target, "track (not a basemap)")


def geo_file(res):
    import geopandas as gpd
    df = gpd.read_file(str(res.path))
    bounds = [round(float(x), 6) for x in df.total_bounds] if len(df) else []
    kinds = df.geometry.geom_type.value_counts().to_dict() if len(df) else {}
    res.facts.update(features=len(df), crs=str(df.crs), bounds=bounds, geometry=kinds, columns=list(df.columns))
    res.facts["summary"] = "Geographic data: %d features (%s), CRS %s, bounds %s." % (
        len(df), ", ".join("%s %d" % kv for kv in kinds.items()), df.crs, bounds)
    cols = [c for c in df.columns if c != "geometry"]
    res.md.append(md_table(df[cols].head(10).itertuples(index=False), cols) if cols else "(no attribute columns)")
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        ax = df.plot(figsize=(8, 8))
        target = res.out / "previews" / "map.png"
        ax.figure.savefig(target, bbox_inches="tight", dpi=120)
        plt.close(ax.figure)
        res.preview(target, "features (not a basemap)")
    except Exception as exc:
        res.problem("map preview", exc)


# ---------------------------------------------------------------- images

def gps_decimal(value, ref):
    try:
        d, m, s = [float(x) for x in value]
        out = d + m / 60 + s / 3600
        return -out if ref in ("S", "W") else out
    except Exception:
        return None


def image(res, pages, depth):
    from PIL import ExifTags, Image
    try:
        import pillow_heif
        pillow_heif.register_heif_opener()
    except Exception:
        pass
    ext = res.path.suffix.lower().lstrip(".")
    meta = {}
    tool = shutil.which("exiftool")
    if tool:
        out = subprocess.run([tool, "-json", "-n", "-q", str(res.path)], capture_output=True, text=True, timeout=60).stdout
        try:
            raw = json.loads(out)[0]
        except (ValueError, IndexError):
            raw = {}
        for k in ("Make", "Model", "LensModel", "DateTimeOriginal", "OffsetTimeOriginal", "ExposureTime", "FNumber",
                  "ISO", "FocalLength", "FocalLengthIn35mmFormat", "ImageWidth", "ImageHeight", "Orientation",
                  "Software", "ColorSpace", "GPSLatitude", "GPSLongitude", "GPSAltitude", "GPSSpeed",
                  "GPSImgDirection", "Flash", "WhiteBalance", "ProfileDescription", "HDRGainMapVersion", "Title",
                  "Description", "Keywords"):
            if raw.get(k) not in (None, ""):
                meta[k] = raw[k]
    target = res.out / "previews" / "image.png"
    if ext in RAW:
        import rawpy
        with rawpy.imread(str(res.path)) as r:
            rgb = r.postprocess(use_camera_wb=True, no_auto_bright=False, output_bps=8)
        from PIL import Image as Img
        img = Img.fromarray(rgb)
        developed = res.out / "previews" / "developed.jpg"
        im2 = img.copy()
        im2.thumbnail((3000, 3000))
        im2.save(developed, "JPEG", quality=92)
        res.preview(developed, "developed from RAW (camera white balance)", ocr=True)
        size = img.size
    else:
        with Image.open(res.path) as im:
            size = im.size
            frames = getattr(im, "n_frames", 1)
            if not meta:
                exif = im.getexif()
                named = {ExifTags.TAGS.get(k, k): v for k, v in exif.items()}
                meta.update({k: str(v)[:100] for k, v in named.items() if k in ("Make", "Model", "DateTime", "Software", "Orientation")})
                gps = exif.get_ifd(0x8825) if hasattr(exif, "get_ifd") else {}
                if gps:
                    lat, lon = gps_decimal(gps.get(2), gps.get(1)), gps_decimal(gps.get(4), gps.get(3))
                    if lat is not None and lon is not None:
                        meta["GPSLatitude"], meta["GPSLongitude"] = round(lat, 6), round(lon, 6)
            res.facts["frames"] = frames
            save_png(im, target, edge=2400)
        res.preview(target, "image", ocr=True)
    res.facts.update(width=size[0], height=size[1], exif=meta)
    bits = ["%dx%d" % size]
    if meta.get("Make") or meta.get("Model"):
        bits.append("%s %s" % (meta.get("Make", ""), meta.get("Model", "")))
    if meta.get("DateTimeOriginal"):
        bits.append("taken %s" % meta["DateTimeOriginal"])
    lat, lon = meta.get("GPSLatitude"), meta.get("GPSLongitude")
    if isinstance(lat, (int, float)) and isinstance(lon, (int, float)):
        bits.append("at %.5f, %.5f (https://maps.apple.com/?ll=%.6f,%.6f)" % (lat, lon, lat, lon))
        res.facts["gps"] = [lat, lon]
    if ext in RAW:
        bits.append("RAW, developed to a JPEG preview")
    res.facts["summary"] = "Image, " + ", ".join(bits) + "."
    if meta:
        res.md.append(md_table(meta.items(), ("metadata", "value")))


# ---------------------------------------------------------------- entry

HANDLERS = {"document": document, "archive": archive, "model3d": model3d, "bio": bio, "data": data, "image": image}


def run(path, out, kind=None, pages=6, depth=0):
    path, out = Path(path), Path(out)
    kind = kind or kind_of(path)
    if kind not in HANDLERS:
        raise SystemExit("not a kind this worker reads: %s" % path.name)
    res = Result(path, out, kind)
    progress(0.02, "reading")
    try:
        HANDLERS[kind](res, pages, depth)
    except Exception as exc:
        res.problem("reading", exc)
        res.facts.setdefault("summary", "Could not read it: %s" % str(exc).splitlines()[0][:200] if str(exc) else type(exc).__name__)
    res.save()
    progress(1.0, "done")
    return res


def main():
    p = argparse.ArgumentParser()
    p.add_argument("file")
    p.add_argument("out")
    p.add_argument("--kind")
    p.add_argument("--pages", type=int, default=6)
    p.add_argument("--depth", type=int, default=0)
    a = p.parse_args()
    run(a.file, a.out, a.kind, a.pages, a.depth)


if __name__ == "__main__":
    main()
