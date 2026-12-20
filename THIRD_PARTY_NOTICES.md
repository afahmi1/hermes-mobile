# Third-party notices

The media digest (`Bridge/bridge_digest.py`, `Bridge/hm_media.py`, `Bridge/bridge_media_plan.py`) is our own
code. It ports ideas, thresholds and small algorithms from the two MIT-licensed projects below (no files were
copied). Their licenses are reproduced as their terms ask.

## tlq5l/agentic-video

https://github.com/tlq5l/agentic-video (read at commit eef496a, 2026-11-26)

Taken: the "same picture" gate (a pixel counts as changed above a luma step of 24, over codec noise), preferring
`avg_frame_rate` to `r_frame_rate`, contact-sheet labels showing frame number and time, and transcript search
scoring (exact phrase 1.0, every word 0.8).

```
MIT License

Copyright (c) 2026 tlq5l

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## LaloHao/video-context

https://github.com/LaloHao/video-context (read at commit 9c11810, 2026-11-11)

Taken: key frames as "a scene change or a floor in time" from one decode pass with a tiny grey copy for
deduplication, OCR line cleaning (at least two letters or digits), an exact "screen at time t" cached beside the
digest, and transcript search that also matches across a line and its neighbours.

```
MIT License

Copyright (c) 2026 Eduardo V.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Voice mode: on-device listening

Voice mode (`App/Sources/Voice/`) listens on the phone with the library and models below. The models are not in the
app bundle: FluidAudio downloads them from Hugging Face the first time voice mode starts, after the person agrees,
into the app's Application Support folder. Settings › Voice shows the same attribution.

- **FluidAudio** 0.17.7 (https://github.com/FluidInference/FluidAudio), Apache License 2.0
  (https://www.apache.org/licenses/LICENSE-2.0). Linked into the app for streaming recognition and voice activity
  detection. Its own third-party licenses are in the package's `ThirdPartyLicenses` folder.
- **Parakeet Realtime EOU 120M** (https://huggingface.co/nvidia/parakeet_realtime_eou_120m-v1), in the Core ML
  conversion by FluidInference (https://huggingface.co/FluidInference/parakeet-realtime-eou-120m-coreml, 160 ms
  chunks). Licensed by NVIDIA Corporation under the NVIDIA Open Model License
  (https://www.nvidia.com/en-us/agreements/enterprise-software/nvidia-open-model-license/). Note: this model is not
  CC BY 4.0. The conversion's model card names the NVIDIA Open Model License and NVIDIA's card lists a non-CC
  license (checked 2026-12-19); the CC BY 4.0 models Zone credits (Parakeet TDT-CTC 110M, Fluid Speech Mini) are not
  used here.
- **Silero VAD** (https://github.com/snakers4/silero-vad), in the Core ML conversion by FluidInference
  (https://huggingface.co/FluidInference/silero-vad-coreml), MIT License:

```
MIT License

Copyright (c) 2020-present Silero Team

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Zone

Zone, Zayd's dictation app (MIT). `App/Packages/ZoneCoreVoice` vendors its personal vocabulary, the matcher that
fixes misheard personal words, the text style pass that runs it, and its interruption policy; `VENDORED.md` there
names the source commit and every change. The voice audio engine and the model store are adapted from Zone's
`AudioCaptureEngine` and `ModelProvisioner`.

```
MIT License

Copyright (c) 2026 Zone contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
