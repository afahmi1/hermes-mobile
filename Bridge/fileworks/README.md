# fileworks

Makes a computer good at opening files, so an agent can work with anything a person sends: a 2 GB screen recording, a 40-sheet workbook, a scanned contract, a deck, a RAW photo, a 3MF plate, a FASTA, a GPX ride.

Two parts, both optional and free:

1. **Tools.** `Brewfile` has the command-line tools (ffmpeg, exiftool, tesseract, poppler, pandoc, LibreOffice, DuckDB, qsv, 7-Zip, ripgrep-all, f3d and more), all open source from Homebrew. `install.sh` builds a separate Python 3.12 environment from `requirements.txt` (MarkItDown, openpyxl, python-pptx, python-docx, PyMuPDF, pandas, polars, pyarrow, pillow-heif, rawpy, trimesh, ezdxf, Biopython, pysam, anndata, RDKit, gemmi, pydicom, geopandas, pyogrio, rasterio and more) and puts `fileworks-python` and `markitdown` on PATH.
2. **Recipes.** `recipes.json` lists ways to open each kind of file, cheapest first. `fileworks-hint FILE` prints only the ones that work on this machine, plus what to install for the rest.

```
brew bundle --file Bridge/fileworks/Brewfile
Bridge/fileworks/install.sh
fileworks-hint ~/Downloads/recording.mov
```

## How Prometheus uses it

When a file arrives, the bridge adds `fileworks-hint`'s lines to the note the agent sees, phrased as a fallback: "if you don't already have a better way to open it, these work on this machine". A model that reads video natively (Gemini) ignores them. A model that only reads text gets a working path to a transcript, frames and on-screen text. The bridge never refuses a file because of the model.

## Rules the recipes follow

- Nothing is uploaded anywhere; every recipe runs locally.
- No recipe downloads a model. Speech to text needs whisper weights, which are installed only with approval.
- `fileworks-python` runs with `-E`, so a host's `PYTHONPATH` (Hermes, pyenv) can't shadow its packages. Python CLIs from elsewhere (`mlx_whisper`, `ocrmypdf`) run under `env -u PYTHONPATH` for the same reason.
- A recipe is listed only when every tool it needs is installed. A recipe with `only` applies to just those extensions.
- `Tests/test_fileworks.py` builds a real file of each kind and runs every recipe that can run here.

## Known gaps

- GDAL from Homebrew conflicts with `fbthrift` on some Macs. Geo files use the GDAL bundled in pyogrio and rasterio instead.
- Windows (Mothership): `install.ps1` is the twin of `install.sh`. It builds the same venv and lists the winget equivalents of the Brewfile; `-Tools` installs the missing ones. Windows has no Apple Vision or mlx-whisper, so OCR is tesseract and local speech is faster-whisper.
- `digest_worker.py` turns one file into Markdown, facts and preview pictures for the bridge's media digest (docs/universal-media.md).
