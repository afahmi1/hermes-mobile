# Generated media playback verification

The bridge projects markers into ordered media references and rechecks the requesting session's transcript and allowed roots before serving a digest. Home-relative markers now expand before the same path checks. With strict Hermes delivery and recent-file trust disabled, the installed gateway rejected all three original locations and accepted byte-identical copies under the active Hermes home's cache/generated directory. The phone-turn guidance now asks for a uniquely named output folder there. The existing project output can still be kept in its requested location.

The bridge accepts a range ending beyond EOF when its start is satisfiable. This matters for a player requesting a fixed window from a short file. Run the offline HTTP probe with the project's Hermes interpreter and the three generated originals.

```bash
source Bridge/hermes-python.sh
hermes_python
PYTHONPATH="$HOME/.hermes/hermes-agent" "$PY" Tests/media_reply_probe.py \
    "$GIF_ONE" "$GIF_TWO" "$MP4"
```

The probe stages copies in a temporary directory, parses the markers with Hermes, projects a synthetic stored row through the bridge, and compares whole-file, oversized end-range and suffix-range responses with the originals.

Run the playback probe on a dedicated booted iOS simulator on Apple silicon. Pass the simulator identifier in SIM_UDID.

```bash
xcrun --sdk iphonesimulator swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    -target arm64-apple-ios17.0-simulator App/Sources/Views/MediaFit.swift \
    Tests/MediaPlaybackProbe.swift -o /tmp/prometheus-media-probe
xcrun simctl spawn "$SIM_UDID" /tmp/prometheus-media-probe \
    "$GIF_ONE" "$GIF_TWO" "$MP4"
```

On iOS 26.2, ImageIO decoded 116 and 96 frames respectively. Both sets of delays summed to six seconds. At a 128-pixel decode cap the probe counted 112 and 89 distinct frames respectively. The MP4 advanced past 0.1 seconds. Starting it again preserved player and asset identity and position. Seeking to the end and starting again restarted playback. A missing-file item failed, and its replacement advanced.

A separate simulator view harness used the transcript image and inline video views with local fixture loading. Pixel comparisons detected motion inline and in both GIF fullscreen covers. With Reduce Motion enabled in simulator Settings, three successive pixel comparisons per sampled area showed zero changes inline and in each fullscreen cover. Accessibility taps opened and dismissed video fullscreen before inline play and again during play. These checks exercised local playback. Network byte counts for AVFoundation, peak process memory, physical-device performance and a live authenticated end-to-end send were outside the measurements.

## Retention, fetch counts and playback controls

The expiry probe now removes its temporary scratch directory before resolving the three generated references. Each staged reference still returns the original bytes. A historical marker pointing exclusively at the removed scratch path fails to resolve. The bridge does not rewrite historical conversations or infer a replacement from its filename.

The media and file routes now page backward past 1,000 messages until they find the authorized reference or reach the beginning. A temporary Hermes database with 1,001 newer replies resolved the older staged file through both the SessionDB and storage readers. The same digest in a different chat returned no file. The ordinary bounded history reads used for title suggestions retain their previous limit.

On a dedicated iOS 26.2 simulator, an isolated loopback server counted requests for each fixture digest. One cold view load fetched the first GIF once and the second GIF once. AVFoundation issued two GETs for the MP4, requesting bytes 0–1 and 0–45586. Four GIF fullscreen openings, inline/fullscreen GIF controls, two video fullscreen openings and a background/foreground transition added zero requests for these three digests. Each tested process relaunch incurred the same cold fetches. These are fixture counts from a view harness, not a general network budget or an account-wide media cache.

With Reduce Motion enabled in Settings, the default GIF poster stayed still. Manual play changed the sampled pixels inline and fullscreen. Manual pause held those pixels still. The poster now uses the middle frame. Video continued playing after dismissing fullscreen; sending the app to the background from fullscreen paused it, and returning left it paused. An audio-only screen using an M4A fixture exposed a button labeled “Audio Recording.m4a,” with “Playing” and “Paused” values and corresponding playback hints. A long press offered no fullscreen entry. These were accessibility-tree checks and taps, not a spoken VoiceOver session.
