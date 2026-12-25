# Vendored from Zone

Source: Zone by Zayd (`/Users/afahmi/Developer/zone`, MIT, see `LICENSE` beside this file),
package `ZoneCore`, commit `013978af69013d43c0afe5d7368333134b3d2fb5`.

Only the parts Prometheus voice mode needs: the personal vocabulary, the matcher that fixes
misheard personal words, the text style pass that runs it, and the interruption policy. No word
lists, no keyboard or spelling code, no recognition engines. About 1,360 lines, 100 KB.

## Files taken (from `ZoneCore/Sources/ZoneCore/`)

| File | Changed |
|---|---|
| `PersonalVocabulary.swift` | Removed `shared`, which reads Zone's App Group (`ZoneContract.appGroup`). Use `PersonalVocabulary(fileURL:)`. |
| `PersonalWordMatcher.swift` | Unchanged. |
| `TextStyle.swift` | `givenNames`, `wordRank` and `isPlainCommonWord` read `WordSource.current` instead of the bundled `given-names.txt` and `en-words.txt` (`WordList`). `isPlainCommonWord` no longer checks the list's casing. |
| `SpokenFormatting.swift` | Unchanged (needed by `TextStyle`). |
| `TextJoiner.swift` | Unchanged (needed by `TextStyle`). |
| `InterruptionPolicy.swift` | Unchanged (also holds `SegmentText`). |

Added here, not from Zone: `WordSource.swift`, the hook that replaces the two word lists.
Also not from Zone: `Sources/AudioEngineGuard`, a small Objective-C target that starts an input-only AVAudioEngine and turns
an exception it raises into an error, for Standby (`App/Sources/Voice/Device/StandbyEngine.swift`). It lives here because
the app target has no Objective-C and no bridging header.

## Not taken

- `Resources/en-words.txt` (1.2 MB frequency list) and `Resources/given-names.txt`. Without them
  the matcher's "never replace an everyday word" guard has no ranks unless the host supplies a
  `WordSource`. Prometheus supplies one backed by the system spell checker (known words count as
  common, so only words the dictionary does not know are ever replaced).
- `Spelling/` and `Keyboard/` (autocorrect and swipe typing), everything else in ZoneCore.
- Zone's app-target code (`AudioCaptureEngine`, `ModelProvisioner`). Prometheus adapts ideas from
  them in `App/Sources/Voice/` instead of copying the files; the comments there say where.
- The `-O` Debug flag from Zone's `Package.swift`: it exists for keyboard speed, which this
  package does not have.

## Updating

Copy the six files again from a newer Zone commit, reapply the changes in the table, update the
commit above, and run `Tests/run-swift.sh` (the `VoiceVocabulary` suite compiles these sources).
