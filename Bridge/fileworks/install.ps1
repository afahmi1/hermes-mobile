# The Windows twin of install.sh: builds the fileworks environment, a Python 3.12 venv with libraries for every
# common file type, and puts fileworks-python.cmd and markitdown.cmd in %USERPROFILE%\.local\bin.
# Idempotent; run again to update. PowerShell 7 or Windows PowerShell 5.1.
#
#   pwsh -File Bridge\fileworks\install.ps1            the Python environment, then a list of the tools present or missing
#   pwsh -File Bridge\fileworks\install.ps1 -Tools     also install the missing command-line tools with winget
#
# The command-line tools are the Brewfile's Windows equivalents (winget ids checked 2026-11-29).
param([switch]$Tools)
$ErrorActionPreference = "Stop"
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root = if ($env:FILEWORKS_HOME) { $env:FILEWORKS_HOME } else { Join-Path $env:USERPROFILE ".local\share\fileworks" }
$Bin = Join-Path $env:USERPROFILE ".local\bin"

$uv = Get-Command uv -ErrorAction SilentlyContinue
if (-not $uv) { throw "uv is required: winget install --id astral-sh.uv -e" }
New-Item -ItemType Directory -Force -Path $Root, $Bin | Out-Null
$Py = Join-Path $Root "venv\Scripts\python.exe"
if (-not (Test-Path $Py)) { & $uv.Source venv --python 3.12 (Join-Path $Root "venv") | Out-Host }

# One package at a time, so one without a Windows wheel is reported, not fatal.
$failed = @()
foreach ($line in Get-Content (Join-Path $Here "requirements.txt")) {
    $pkg = $line.Trim()
    if (-not $pkg -or $pkg.StartsWith("#")) { continue }
    & $uv.Source pip install --quiet --python $Py $pkg 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { $failed += $pkg }
}

# -E: ignore PYTHONPATH/PYTHONHOME from a host (Hermes) so their packages never shadow ours.
Set-Content -Encoding ascii -Path (Join-Path $Bin "fileworks-python.cmd") -Value "@`"$Py`" -E %*"
Set-Content -Encoding ascii -Path (Join-Path $Bin "markitdown.cmd") -Value "@`"$Py`" -E -m markitdown %*"
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if (($userPath -split ";") -notcontains $Bin) {
    [Environment]::SetEnvironmentVariable("Path", ($userPath.TrimEnd(";") + ";" + $Bin), "User")
    Write-Host "Added $Bin to your PATH (new terminals see it)."
}

& $Py -E (Join-Path $Here "selftest.py") | Out-Host
if ($failed.Count) { Write-Host ("not installed (no Windows wheel or a build failed): " + ($failed -join ", ")) }

# Command-line tools: present, missing, or installed now with -Tools. ($toolIds, not $tools: PowerShell names are
# case-insensitive, and $tools would be the -Tools switch.)
$toolIds = [ordered]@{
    "ffmpeg"    = "Gyan.FFmpeg";                       # video and audio
    "tesseract" = "UB-Mannheim.TesseractOCR";          # OCR (Windows has no Apple Vision)
    "soffice"   = "TheDocumentFoundation.LibreOffice"; # Office and odd documents to PDF, slide pictures
    "pandoc"    = "JohnMacFarlane.Pandoc";             # documents between formats
    "7z"        = "7zip.7zip";                         # every archive format
    "qpdf"      = "QPDF.QPDF";                         # PDF structure, decrypt
    "exiftool"  = "OliverBetz.ExifTool";               # metadata of everything
    "pdftoppm"  = "oschwartz10612.Poppler";            # PDF render and text
    "yt-dlp"    = "yt-dlp.yt-dlp";                     # video links
    "duckdb"    = "DuckDB.cli";                        # SQL on CSV, Parquet, JSON
    "f3d"       = "f3d-app.f3d";                       # render 3D models to PNG
    "FreeCADCmd"= "FreeCAD.FreeCAD";                   # read STEP and IGES
    "magick"    = "ImageMagick.ImageMagick";           # convert and inspect images
    "jq"        = "jqlang.jq"                          # JSON
}
$missing = @()
foreach ($name in $toolIds.Keys) {
    if (Get-Command $name -ErrorAction SilentlyContinue) { Write-Host ("  ok       " + $name) }
    else { $missing += $name; Write-Host ("  missing  " + $name + "   winget install --id " + $toolIds[$name] + " -e") }
}
if ($Tools -and $missing.Count) {
    foreach ($name in $missing) {
        winget install --id $toolIds[$name] -e --silent --accept-package-agreements --accept-source-agreements | Out-Host
    }
}
Write-Host "Speech: Windows has no mlx-whisper. For local transcripts on the GPU, add faster-whisper to this venv"
Write-Host "  (uv pip install --python `"$Py`" faster-whisper) and set HM_FASTER_WHISPER_PYTHON=$Py for the bridge."
