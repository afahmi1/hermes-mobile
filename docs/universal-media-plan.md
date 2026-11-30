# Universal media: any file, any size, any model

Goal: you send Prometheus any file (a 2 GB 4K screen recording, an hour of audio, a burst, a spatial video, a zip, a CAD file) and whatever model is on the other end works with it. Gemini watches the video natively. Claude and GPT see the right frames. DeepSeek and other text-only models read a transcript, the on-screen text and a scene timeline. The bridge never refuses a file because of the model.

## Where we are (2026-11-29)

- The bridge already treats any file as a file (PRs #67, #69): no type allowlist, 2 GB cap, Range downloads, a probe note for video (duration, size, codec, audio), and the file path for the agent.
- **That code is not live.** The Mac bridge runs release `268d80f6b739`, from before #67. Until it is deployed, phone videos still hit the old "approved frames" rule. Deploy first:
  `HM_BRIDGE_ONLY=1 ~/Desktop/Scripts/hm-deploy.sh ~/Desktop/Projects/hermes-mobile-times` (needs no running turns).
- T3 does the same at its core: images go to the model inline; everything else is saved and its path goes into the message (`providerMessageTextWithAttachmentPaths`). The agent decides what to run.

## Prior work to build on (checked 2026-11-29)

| Project | What to take |
| --- | --- |
| [tlq5l/agentic-video](https://github.com/tlq5l/agentic-video) (MIT, MCP, 20 tools) | The drill-down toolset: contact sheets with burned-in timestamps, overview chunks, inspect windows, transcript search, cut detection, optional CLIP search. Closest to "Gemini agentic video" for any model. |
| [LaloHao/video-context](https://github.com/LaloHao/video-context) (MCP) | mlx-whisper on Apple silicon, OCR of every key frame (code and URLs shown but never said), cache by path+size+mtime, search across all past videos. |
| [dreamers-laboratory/video-input-to-modern-llm](https://github.com/dreamers-laboratory/video-input-to-modern-llm) | Token budgeting per model family (Claude pixels/750, OpenAI tile and patch rules): fewer frames first, then lower resolution, never silently over. |
| [kandotrun/hermes-video-understanding](https://github.com/kandotrun/hermes-video-understanding) | Hermes plugin pattern: native video to the vision backend, storyboard fallback, STT through Hermes' own provider. |
| [Gemini agentic video](https://ai.google.dev/gemini-api/docs/video-understanding) | The target behaviour: read the transcript first, load only the visual windows the question needs (up to 88% fewer tokens on long video). |
| Hermes `video_analyze` | Already exists; on text-only main models it falls back to an auxiliary vision model. |

## Design: three tiers, decided per model at send time

**Tier 0, the pipe (exists, deploy it).** Every file lands byte for byte with its path, type, size and SHA-256. Nothing is ever refused because of the model.

**Tier 1, the digest (new, on the Mac, while it uploads).** For video and audio the bridge builds a sidecar folder keyed by SHA-256, cached forever and reused on re-send:
- `probe.json`: duration, size, fps (VFR aware), rotation, HDR/Dolby Vision, codec, tracks (stereo/spatial, Cinematic metadata), audio.
- `transcript.vtt` + `.json`: mlx-whisper on the Mac (Mothership: faster-whisper on the 2080 Ti), word timestamps, language detected.
- `scenes.json` + `frames/`: scene-cut keyframes (ffmpeg `scdet`/`select=gt(scene,T)`) with a floor of one per N seconds and near-duplicate removal. Screen recordings barely change, so fall back to uniform sampling and rely on OCR.
- `sheets/`: contact sheets, 3x3 frames, timestamp burned into each cell.
- `ocr.json`: on-screen text per key frame (Apple Vision `VNRecognizeTextRequest` via a tiny Swift helper; tesseract fallback).
- `digest.md`: one page combining a timeline, the transcript and the screen text, with a pointer to every file.

Long work runs in the background; the phone shows "Preparing video: transcript 40%". The turn can start before the digest finishes; the note says what is still coming.

**Tier 2, by capability of the model that runs the turn:**
- Native video (Gemini): send the video itself (or Files API) and the digest as backup.
- Images (Claude, GPT, Grok): attach contact sheets inline within a token budget per family, plus the transcript; full frames on demand.
- Text only (DeepSeek and friends): `digest.md` inline: timeline, transcript, OCR, scene descriptions (one call to an auxiliary vision model per sheet, cached).
- Every model also gets drill-down tools (agentic-video's MCP, or our own thin wrapper): "frames 1:10 to 1:40", "when is 'launch' said", "exact screen at 3:07".

## Edge cases to cover with tests

- 2 GB 4K HDR HEVC; 10-bit/Dolby Vision tone-mapped for frames; rotation metadata.
- Variable frame rate iPhone video; timestamps from PTS, not frame index.
- Spatial MV-HEVC and Cinematic: describe and use the primary view.
- Screen recordings: low scene change, high OCR value.
- Silent video; audio-only (m4a, mp3, caf, voice memo); music (no speech, so skip the transcript and say so).
- Corrupt or partial upload; truncated moov atom (ffmpeg `-err_detect ignore_err`); zero-length.
- Several videos in one message; the same video sent twice (cache hit by hash).
- Very long (2 h): chunked transcript, overview sheets, never everything inline.
- Links (YouTube, X, TikTok): yt-dlp with captions first.
- Mothership (Windows) parity: ffmpeg and whisper present, paths.
- Privacy: everything local; no upload to a third party unless the chosen model is that provider.

## Acceptance

A 10-minute 4K screen recording sent from the phone to (a) Claude, (b) GPT, (c) DeepSeek and (d) Gemini, each asked "what happens at 4:20 and what URL is on screen?". All four answer correctly. The second send of the same file reuses the cache. The suites pass, and the phone shows the preparing progress.
