# Universal media: how it works

Any video or audio file the phone sends gets a digest on this computer, and the model that runs the turn is
handed the part of it that model can use. The plan and acceptance test are in
[universal-media-plan.md](universal-media-plan.md); this page is what was built.

## The flow

1. **Upload.** The phone sends the file through resumable uploads. When the last byte arrives and the SHA-256
   checks out, `bridge_uploads.ON_COMPLETE` starts the digest. A video is often finished before the message that
   carries it is sent.
2. **Send.** `start_primary` stages the file as before. `transcribe_media` now starts (or reuses) the digest and
   mirrors it into the bot's `attachments/mobile/digests/<sha256>/` by hard links, so every terminal backend can
   read it. It no longer blocks the request on speech-to-text.
3. **Prepare.** Before the first submit, `_prepare_media` asks Hermes what the turn's model can take, then waits up
   to `HM_MEDIA_WAIT_SECONDS` (180) for the digest. The phone shows `Preparing video: transcript, key frames 40%`
   as `status` events marked `progress: true`. These are sent on a new step or every 10 percent, and the app puts
   them in the working row, not the thinking log. Stop works while preparing: nothing has been submitted, so the
   turn ends as cancelled.
4. **Send for the model.** The final text and any contact sheets are written back to the receipt journal
   (`reprompt`) before the first `prompt.submit`, so a restart resubmits exactly that.

## Tier 1: the digest (`Bridge/bridge_digest.py`)

The digest is cached by SHA-256 under `<state>/media-digests/<sha>/` (the state folder is `~/.hermes/mobile`) and
kept forever. `HERMES_MOBILE_DIGEST_DAYS` turns on pruning of digests unused that long.

| File | What |
| --- | --- |
| `status.json` | Steps, progress, notes (HDR, rotation, VFR, cut off), timings, the original's paths |
| `probe.json` | Duration, display size after rotation, fps, VFR (measured from packet timestamps), HDR/HLG/Dolby Vision, bit depth, spatial, tracks |
| `transcript.json` / `.vtt` / `.txt` | Segments with word timestamps and the language detected |
| `scenes.json`, `frames/` | Key frames (long edge 1920) with the presentation time of the frame actually decoded |
| `ocr.json` | On-screen text per key frame |
| `sheets/`, `overview/` | 3x3 contact sheets, 1560 px wide (fits Claude's 1568 edge), number and time under each cell; four overview sheets span a long video |
| `watch/part-NN.mp4` | 720p, 2 fps, mono audio, at most 15 minutes and 30 MB a part (Hermes `video_analyze` caps base64 at 50 MB) |
| `digest.md` | Facts and one timeline merging screen text (only lines new since the previous frame) and speech |

How each step works, and why:

- **Key frames.** One decode pass makes tiny grey copies. When the keyframes alone sample the video densely
  (mean gap 1 s or less, never 3 s), only keyframes are decoded, with times from `showinfo`. On the 10 minute 4K
  HEVC acceptance file this took frame analysis from 106 s to 9 s, because the hardware decoder is the bottleneck.
  Otherwise `fps=R:round=up` is used. `round=up` makes a sample the frame on screen at that moment; the default,
  `near`, can show a frame from half a sample in the future.
- **Screen or camera.** A recording counts as "screen" when most neighbouring samples change under 0.3% of their
  pixels, which allows a status-bar clock ticking every second. Screen recordings keep a frame whenever 0.2% of
  the picture changed since the last kept frame: a new URL counts, the clock does not. Each kept frame waits up to
  2 s for the page to stop drawing. Camera footage keeps hard cuts (a spike against the neighbouring median) and
  drift (12% changed), at least 3 s apart. A floor in time and a 400-frame cap apply to both.
- **Exact frames.** On a Mac a small Swift helper (`media_helper.swift`, compiled once and cached by source
  hash) uses AVFoundation. It tone maps HDR to SDR, applies rotation and takes the primary eye of spatial video.
  This ffmpeg has no `zscale`, so it can't do HDR itself. Elsewhere ffmpeg seeks and tone maps when `zscale` is
  present.
- **Speech.** Audio is decoded to 16 kHz mono. Loudness per 100 ms finds the audible stretches, and only those
  are passed to whisper as clip timestamps. Engines are tried in this order: mlx-whisper (Apple silicon, cached
  large-v3-turbo), faster-whisper (CUDA, typically on Windows), whisper.cpp, openai-whisper. The profile's own configured
  speech-to-text is the last resort and the digest says so.
- **Cleaning whisper's output.** Segments over silence are dropped, as are symbol-only lines and loops (a stock
  line like "Thank you." three or more times, or any short line repeated through most of the file). Fewer than
  three words left means "no speech found (music or ambient sound)". `--hallucination-silence-threshold` is not
  used: it took 3:48 instead of 20 s on the acceptance file.
- **OCR.** Apple Vision runs with language correction off, so `atlas-demo.dev` stays as written. tesseract is the
  fallback. Lines need at least two letters or digits.
- **Damaged files.** An empty file, or one whose index is missing ("moov atom"), fails with a plain reason and no
  path. A cut-off tail keeps what decodes and notes "only the first 0:06 of 0:10 could be decoded".
- **Failures that aren't the file's fault.** If the source vanished mid-build or a tool errored, the next
  `ensure()` retries. A digest with failed steps gets one rebuild.

## Every other file (`Bridge/fileworks/digest_worker.py`)

Documents, archives, 3D and CAD, biology and chemistry, data and photos get a digest too. A worker reads the file
under `fileworks-python` (Bridge/fileworks: a Python 3.12 venv, never Hermes's own environment) and writes
`extract.md`, `facts.json` and `previews/`. The bridge OCRs the pictures the worker marks (scanned pages, photos,
developed RAW) and writes `digest.md`. The steps are `extract`, `ocr` and `digest`, with the same cache, progress,
mirror into the profile and drill-down folder as video.

| Kind | Read | Pictures |
| --- | --- | --- |
| PDF | Text per page under `## Page N`, tables as Markdown, metadata. A page without a text layer is marked scanned and OCR'd. | The first 6 pages, plus every scanned page up to 30 |
| Word, PowerPoint, Excel, HTML, EPUB, Outlook `.msg`, notebooks | MarkItDown, with slide titles and speaker notes, sheet names and sizes, and headings | First pages or slides, through LibreOffice |
| Legacy and other suites: `.doc .ppt .xls .rtf .odt .ods .odp .pages .numbers .key` | Converted by LibreOffice first (iWork falls back to the bundle's own preview PDF) | First pages or slides |
| Email `.eml` | Headers, the body (HTML as Markdown), and each attachment digested in place | |
| Archives (zip, 7z, rar, tar, gz, iso...) | The full listing. Readable files inside (at most 20, 50 MB each, 200 MB in all, two levels) are unpacked under flat names inside the digest and digested. Links and programs are never unpacked. | |
| 3D: STL, 3MF, OBJ, PLY, glTF/GLB, OFF | Size and bounds, triangles, watertight, volume, area, separate bodies | f3d render, or a matplotlib projection |
| CAD: STEP, IGES | FreeCAD's `freecadcmd`: solids, faces, size, volume, area | Tessellated and rendered |
| DXF | Units, size, entities by type, layers, text in the drawing | ezdxf drawing |
| FASTA/FASTQ | Records, lengths, N50, GC%, mean quality | |
| GenBank | Records, organism, feature counts | |
| PDB/mmCIF | Chains, sequences, atoms, resolution, ligands | |
| BAM/SAM/CRAM | References, sort order, read groups, programs, mapping rate of the first 100k reads | |
| VCF/BCF | Samples, contigs, INFO/FORMAT fields, SNV and indel counts | |
| h5ad | Cells x genes, obs columns with top values, layers, embeddings | |
| SDF, MOL, SMILES | Formula, MW, logP, HBD/HBA, SMILES | A structure grid |
| DICOM | Modality, size, spacing, study. Patient identifiers are named as present and never shown. | Windowed image |
| CSV, Parquet, Arrow | DuckDB schema, row count, first rows, column statistics | |
| SQLite | Tables and views, columns, row counts, sample rows (read only) | |
| JSON, JSONL | Structure, fields, first records | |
| HDF5/NetCDF, NumPy | Tree, shapes, dtypes, value ranges | |
| GPX, GeoJSON, KML, GeoPackage, Shapefile | Distance, climb, times, CRS, bounds, features | A plot of the track or features |
| Photos (JPEG, PNG, HEIC, TIFF, WebP...) | EXIF: camera, lens, settings, time, GPS as decimal plus a map link. Any text in the picture via OCR. | |
| RAW (DNG, CR2/CR3, NEF, ARW...) | The same, plus a developed JPEG (camera white balance) | The developed copy |

What each model gets:

- **Image models.** The page, slide and render pictures are attached within the same image budget as contact
  sheets: the first pages first, fewer when over budget, never silently.
- **Text models.** The digest inline: 40,000 characters for text models and 20,000 for image models, cut at a
  line, with a pointer to the rest.
- **Small text files** (a CSV under 100 KB) also arrive as sent.
- **Photos** are attached as before, and their details (EXIF, GPS, OCR) are added as one line each.
- **Fileworks recipes per file.** Every received file's note ends with `hint.note(path)` from
  `Bridge/fileworks/hint.py`: the recipes from `recipes.json` whose tools are installed here, with the exact command
  for that file, phrased as a fallback ("If you don't already have a better way to open it, these work on this
  machine"). They never replace native handling. A photo the model already sees, and the bridge's own contact
  sheets, get none. One closing sentence says that everything named is installed, so a turn uses it instead of
  installing packages.
  - When a file's kind is only guessed from its bytes (no known extension), the "what is this file really"
    (`file -b`) recipe comes first: `file` calls some noise a Targa image.
  - The service's PATH: launchd starts services with `/usr/bin:/bin`, so `run-bridge.sh` adds `~/.local/bin`,
    Homebrew and `/usr/local/bin`, and the bridge does the same before it asks `hint.py`. Otherwise installed tools
    would read as missing.
- **Waiting.** A message holding only photos waits at most 20 s for their details.

The fileworks environment is built by `Bridge/fileworks/install.sh` on macOS and Linux, and by
`Bridge/fileworks/install.ps1` on Windows. The PowerShell twin builds the same venv with uv, writes
`fileworks-python.cmd` and `markitdown.cmd` to `%USERPROFILE%\.local\bin` and adds that folder to PATH, runs the
selftest, and lists the command-line tools present or missing. `-Tools` installs the missing ones with winget.
The bridge runs the venv's interpreter directly with `-E` (what `fileworks-python` runs) and without PYTHONPATH
or PYTHONHOME, so Hermes's packages can never shadow fileworks'. The other Python programs it runs (`mlx_whisper`,
`whisper`, faster-whisper) also get that clean environment (`bridge_digest.clean_env`, the same as
`env -u PYTHONPATH -u PYTHONHOME`). Hermes's own speech-to-text is the exception, since it needs Hermes's Python.
Nothing uses ffmpeg's `drawtext`, which Homebrew's ffmpeg lacks: key frames carry their time in the file name
(`f00006-0258.00s.jpg`), and contact sheets are labelled with Pillow.

## Tier 2: native first (`Bridge/bridge_media_plan.py`)

**The rule.** If the model can ingest the file's type itself, it gets the ORIGINAL file natively, at full quality,
as the primary input. The digest, contact sheets and fileworks recipes are appended as backup context, never as a
replacement and never as a downgrade. Only when the model can't take that type does the digest become the primary
input, by any means: frames and pages to image models; transcript, screen text and scene captions to text-only
models; fileworks recipes for anything else.

**The capability table** (`build`, per turn, per model and provider route) has two halves:

- **What the model takes** (`takes`: image, video, audio, pdf): Hermes's model catalog (models.dev metadata), unioned
  with `OVERRIDES` for routes the catalog lags (the Claude subscription route lists only images; Claude reads PDFs).
  An unknown model is taken as images plus text, and nothing is asked.
- **How this Hermes can put each type in front of the model** (`deliver`), detected rather than assumed:

| Route | Meaning | Today on this Mac |
| --- | --- | --- |
| `attach` | A native attachment on `prompt.submit` | Images only (PNG, JPEG, GIF, WebP; 10 a message). Hermes's API server rejects file parts and non-image data URLs. |
| `tool` | Hermes hands the file to the same model through a tool | Video through `video_analyze`. With `auxiliary.vision: auto` it follows the turn's model, so Gemini watches the original, up to 50 MB of base64 (about 37 MB raw). |
| `video_tool` | Audio for a model that hears audio but has no audio route | The digest's listening copy (the original sound under a still frame) through `video_analyze` |
| `pages` | A PDF, or a document converted to one, for an image model that can't get the PDF | Its pages as full-size images (what providers make of a PDF themselves), up to the native image count |
| none | No native route | The digest is primary |

The bridge reads the attachment types the installed Hermes admits (`gateway.session_ingress_media._ATTACHMENT_MIMES`)
at run time. When upstream PR #160119 (native audio and PDF/Office attachments, stacked on #158926 native video)
lands, `attach` switches on for PDF, audio and video with no bridge change. A document's LibreOffice PDF is kept
(`converted.pdf`) for that day.

**What each model gets on this Mac:**

| Model | Video | PDF or document | Audio | Photos |
| --- | --- | --- | --- | --- |
| Gemini 2.5 Flash / 3 | **The original through `video_analyze`.** A copy only above the tool's limit, and the note says why. Sheets and timeline are backup. | Its pages as images, with the text as backup | **The original sound** via the listening copy, with the transcript as backup | The photo itself |
| Claude Opus 5.5, GPT-5.5, DeepSeek V4.1 Flash | Contact sheets as primary (none of them takes video), plus the timeline | Its pages as images (the PDF itself once Hermes admits PDFs), with the text as backup | The transcript | The photo itself |
| DeepSeek V4 Pro (text only) | The timeline, plus scene captions (one line per key frame from the profile's vision model, made once and cached in `captions.json`) | The digest text | The transcript | Hermes describes the photo (its own text mode); EXIF, GPS and OCR are added |

- **Notes say which is which.** Each note says `PRIMARY` first and `BACKUP` after, so the model reads the original
  before the digest.
- **Budgets.** `HM_MEDIA_PAGE_TOKENS` (24,000) covers a PDF's pages and `HM_MEDIA_IMAGE_TOKENS` (10,000) covers sheets
  and renders. Both share Hermes's 10 native attachments with the user's own photos, originals first.
- **Steers and queued messages.** A steer carries text only. Queued messages get the same plan as a first send.
- **The image format.** Everything the bridge stages for a model is a JPEG (or the original file). Until this change
  page and slide previews were PNGs, which the submit path drops: they were never actually attached.

## Drill-down (`Bridge/hm_media.py`)

The note gives the exact command, with the bridge's own Python, which has Pillow and numpy. Any model can run it
from the terminal:

```
hm_media.py at <digest> 4:20            the exact frame then (an image path for vision_analyze), its screen text, speech around it
hm_media.py frames <digest> 4:00 4:40   a contact sheet of that window, with each frame's new screen text
hm_media.py search <digest> deploy      when a word is said or shown (--all searches every digest)
hm_media.py transcript|text <digest> [from to]
hm_media.py wait <digest>               wait for a digest still being prepared
hm_media.py digest <file>               digest any local video or audio file
```

Exact frames are cached in the digest's `screens/`. When the original file has expired, the nearest key frame is
used and the output says so.

## Settings

| Variable | Default | Effect |
| --- | --- | --- |
| `HM_MEDIA_DIGEST` | `1` | `0` turns digests off (files go by path as before) |
| `HM_MEDIA_WAIT_SECONDS` | `180` | How long a turn waits for its digests before sending what is ready |
| `HM_MEDIA_IMAGE_TOKENS` | `10000` | Contact-sheet image budget per message |
| `HM_MEDIA_TEXT_CHARS` | `40000` | Inline timeline budget for text-only models |
| `HM_MEDIA_PARALLEL` | `2` | Digests built at once |
| `HM_MEDIA_STT` | (first available) | Force a speech engine: `mlx-whisper`, `faster-whisper`, `whisper.cpp`, `openai-whisper`, `hermes-stt` |
| `HM_WHISPER_MODEL` | cached large-v3-turbo | mlx-whisper model (Hugging Face repo) |
| `HM_FASTER_WHISPER_PYTHON`, `HM_FASTER_WHISPER_MODEL` | | faster-whisper interpreter and model (Windows with CUDA) |
| `HM_WHISPER_CPP_MODEL` | | Path to a ggml model; enables whisper.cpp |
| `HERMES_MOBILE_DIGEST_DAYS` | `0` (keep) | Prune digests unused this many days |

`--doctor` reports the tools in use ("speech by mlx-whisper, screen text by Apple Vision") and what to install
when one is missing.

## Tests

- **`Tests/test_native_first.py` (18 tests).** Per capability profile (Gemini, Claude, GPT, DeepSeek V4.1 Flash,
  text only, and the same models on a Hermes that admits PDF, audio and video), what is sent natively versus as
  digest:
  - Gemini is told to watch the original video, or gets it attached, bit for bit.
  - Image models get contact sheets as JPEG and PDF pages as primary.
  - The PDF itself goes once Hermes admits it.
  - A text-only model gets transcript, screen text and stubbed scene captions.
  - Gemini hears the listening copy.
  - Photos always go as themselves.
- **`Tests/test_attachment_hints.py` (6 tests).** A received `.xlsx`, `.mov` and `.fasta` each carry their
  installed recipes with the exact commands. An unknown blob gets the `file -b` line, even one `file` mistakes for an
  image. A photo the model sees gets none.
- **`Tests/test_file_digest.py` (12 tests).** Covers 40 real fixtures from `Tests/file_fixtures.py`, with every kind
  above. Each fixture carries a fact the digest must contain. The tests also cover:
  - OCR of a scanned page;
  - archive safety (an entry naming `../escape.txt`, a program inside the zip);
  - DICOM identifiers withheld;
  - photo GPS and OCR;
  - the text and image notes, the preview budget, a damaged file and an empty file.
- **`Tests/test_media_digest.py` (34 tests).** Real digests of synthesized fixtures. The fixtures cover a screen
  recording with speech and changing URLs, silent video, VFR, rotation, HLG HDR, cut-off index, cut-off tail, an
  empty file, music, and voice memos in m4a, mp3 and caf. The tests also cover:
  - key frame selection on synthetic frames, transcript cleaning, image costs and budgets, and condensing;
  - capability tiers;
  - the turn engine: it waits, freezes the text, rewrites the journal and attaches sheets; it sends progress
    events; Stop works while preparing;
  - the upload hook;
  - every drill-down command.
- **`Tests/MediaProgressTests.swift`.** The app keeps progress labels out of the thinking log.
- **`Tests/media_fixtures.py`.** Makes every fixture. `media_fixtures.py all <dir>` builds the 10 minute 4K
  acceptance recording and the edge cases, including a 2 hour video.
- **`Tests/media_e2e.py`.** The end-to-end acceptance. It runs this checkout's bridge on a spare port with its own
  state folder against the live gateway, then uploads, sends and reads events per model.

## Lessons (measured while building it)

- **The hardware decoder is the bottleneck on 4K HEVC.** Decoding all 18,000 frames took about 100 s however the
  frames were scaled (CPU at 9%). Decoding keyframes only took 10.6 s.
- **`fps` rounds to the nearest frame by default.** A sample can show a frame from the future. Use `round=up`.
- **`--hallucination-silence-threshold` costs 11x.** It took 3:48 instead of 20 s, and clip timestamps plus the
  quiet-span check remove the same hallucinations.
- **Whisper invents confident lines in silence and on tones.** "Thank you." has a no-speech probability of 0.0,
  and was produced 223 times on a 2 hour test tone. Judge silence by loudness, and loops by repetition.
- **A ticking status-bar clock defeats "identical frame" tests.** Classify by the share of pixels changed, not by
  equality.
- **`video_analyze` availability depends on the turn's model, not the profile's default.** With `auxiliary.vision:
  auto` it follows the main model. Asking about the profile default (Claude) answered "no video" even for turns
  that run Gemini.
- **Hermes's interpreter relaunches itself** when `hermes_cli` is imported with `HERMES_HOME` set and
  `HERMES_DISABLE_LAZY_INSTALLS` unset. The relaunched interpreter lacks the venv's packages. Child probes set it.
- **The Windows test gateway (2026-11-29) had ffmpeg but no OCR, local whisper or yt-dlp.** There, digests get key frames, sheets
  and the watch copy, with speech only through the profile's speech-to-text. To match the Mac:
  - `winget install UB-Mannheim.TesseractOCR`
  - faster-whisper in a venv with CUDA for the GPU, then set `HM_FASTER_WHISPER_PYTHON`
  - `winget install yt-dlp`
- **Atomic writes from several threads need unique temporary names.** The build, `ensure()` and `export()` all
  write `status.json`. With one shared `status.json.tmp`, one writer renamed another's file away, and a deck's
  digest failed in the acceptance run.
- **PowerShell variable names are case-insensitive.** In `install.ps1`, `$tools` was the `-Tools` switch.
- **Library drift seen while building:**
  - DuckDB relations no longer return results (`execute()` does).
  - gemmi's `InfoMap` has no `.get`.
  - anndata in backed mode lists a phantom `None` layer.
  - LibreOffice can't render EPUB.
- **A note must never claim an attachment that isn't sent.** The bridge staged page previews as PNG; the submit path
  forwards only JPEG natives, so "Attached so you can see them: slide 1..." was false and the model answered from
  text. Every native item now goes through one check (`_sent_natively`), and the tests read the staged bytes.
- **The model you request is not always the model that runs.** The "GPT-5.5" acceptance chat ran grok-4.7 through
  Hermes's fallback providers. Check the session's model before crediting a result.
- **Hermes reuses a chat with the same title.** The acceptance driver titles each chat with the file, the model
  and a random suffix.

## Acceptance (2026-11-29, on this Mac)

These runs predate native first. Each one started a real Hermes chat, visible on the phone. They were archived with
`hermes sessions archive --title "[universal media acceptance]" --yes`. From then on, routing is tested with the
capability profiles in `Tests/media_profiles.py`, with the model call stubbed. One live check runs at the end,
and its chat is archived too.

`Tests/media_e2e.py` ran this branch's bridge on a spare port with its own state folder against the live gateway.
It uploaded and sent like the phone, and read the reply.

**10 minute 4K HEVC screen recording.** Asked "what happens at 4:20 and what URL is on screen?". The four sends
were made in sequence. The first one waited for the digest; the other three reused it from cache.

| Model | Tier | Answer | Time |
| --- | --- | --- | --- |
| Claude Opus 5.5 | images | Deploy of release 4.20, `https://atlas-demo.dev/releases/v4-20?build=7731`. Checked the 4:20 frame with `hm_media at`. | 72 s, including the digest |
| DeepSeek V4 Pro (text only) | text | Same. Pulled the frame and looked at it with `vision_analyze`. | 59 s |
| GPT-5.5 (requested) | images | Same, but the session shows **grok-4.7** ran it: Hermes fell back from the `openai-codex` route. GPT itself was not tested. | 57 s |
| Gemini 2.5 Flash | video | Same, from the sheets and timeline | 36 s |

**Documents**, each asked of DeepSeek V4 Pro and Claude Opus 5.5:

| File | Question | Result |
| --- | --- | --- |
| Scanned invoice PDF (text only as pixels) | Total due and where to pay | `$412.50`, `scan.atlas-demo.dev/invoice/88`: both models, via OCR |
| Slide deck | Titles in order and the first slide's speaker note | Launch plan, Timeline, Risks; "Mention the waitlist": both models |

In the deck run, the status race above failed that digest. Claude read the file itself with the toolbox it was
told about, and still answered correctly. The race is fixed and covered by a test. Rerun on the fix, the digest finished, the phone showed "Preparing document: reading 48%", and Claude answered from the digest with no tool calls (34 s).

## Final live check (native first, 2026-11-29)

There was one live check, then its chat was archived. Gemini 2.5 Flash was sent the 10 minute 1080p recording
(21.8 MB, inside `video_analyze`'s limit) and asked what happens at 4:20 and what URL is on screen.

- **Routing was as designed.** The real capability probe gave video `tool` and audio `video_tool`. The note Gemini
  received began "PRIMARY: watch the original first: call video_analyze with video_url set to" the original file,
  with two contact sheets attached as backup. The phone showed "Preparing video: ..." while the digest was built.
- **The answer was correct:** release 4.20 deployed, `https://atlas-demo.dev/releases/v4-20?build=7731`, in 29 s.
- **The model did not call `video_analyze`.** It answered from the backup sheets and timeline, which already held
  the answer. Gateway sessions get the `cli` toolset, where the tool is enabled, so it was offered. So the
  "watch the original" path is proven up to the instruction the model receives, but not through a real
  `video_analyze` call. A question the backup can't answer (motion, sound) would exercise it.
