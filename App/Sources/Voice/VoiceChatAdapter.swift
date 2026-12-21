import Foundation
#if canImport(ZoneCoreVoice)
import ZoneCoreVoice
#endif
#if canImport(UIKit)
import UIKit
#endif

/// The chat's side of voice mode: spoken turns and steers go through the same send and steer paths as typed ones
/// (staged on disk first, retried with the same id), so they appear as normal messages.
extension ChatModel: VoiceChat {
    var runningTurnID: String? {
        if case .replying(let run) = runPhase { return run }
        return nil
    }

    func sendVoiceTurn(_ text: String, voiceSession: String, timing: VoiceSendTiming?) async -> Bool {
        // A turn still starting has no run id yet: the words guide it instead of being refused.
        if isRunning { return await steerSpoken(text, voiceSession: voiceSession) }
        await send(text, voiceSession: voiceSession, voiceTiming: timing)
        return error == nil
    }

    func steerSpoken(_ text: String, voiceSession: String?) async -> Bool {
        await enqueue(text, mode: "steer", attachments: [], spoken: true, voiceSession: voiceSession)
    }

    func stopTurn() async { await stop() }

    var draftChat: (profile: String, session: String)? {
        guard runPhase == .idle, outgoing.isEmpty, let sessionId else { return nil }
        return (profile, sessionId)
    }
}

/// The personal vocabulary pass on a final transcript (docs/voice/CONTRACT.md: "the personal vocabulary pass
/// from ZoneCore on the final text"): Zone's `TextStyle.formal` with the person's words, so a misheard name
/// takes its stored spelling and the turn reads like a typed message (capital first letter, closing mark).
enum VoiceTextPass {
    /// The words file, in Application Support (the app's own, not Zone's App Group).
    static func vocabulary(_ fileManager: FileManager = .default) -> PersonalVocabulary? {
        guard let support = try? fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true) else { return nil }
        return PersonalVocabulary(fileURL: support.appendingPathComponent("Voice/words.json"))
    }

    /// The pass for a session: the words are read once, when voice mode starts.
    static func make(vocabulary: PersonalVocabulary? = vocabulary()) -> (String) -> String {
        installDictionary()
        let words = (try? vocabulary?.words()) ?? []
        return { text in apply(text, personalWords: words) }
    }

    static func apply(_ text: String, personalWords: [String]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return TextStyle.formal.apply(trimmed, personalWords: personalWords)
    }

    /// Zone ranks words with a 1.2 MB list that is not vendored. On the phone the system dictionary stands in:
    /// a word it knows counts as common, so the matcher replaces only words the dictionary does not know.
    static func installDictionary() {
        #if canImport(UIKit)
        WordSource.current = WordSource(rank: { word in
            let check: @Sendable () -> Int? = {
                MainActor.assumeIsolated {
                    let checker = UITextChecker()
                    let range = NSRange(location: 0, length: (word as NSString).length)
                    let miss = checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: "en_US")
                    return miss.location == NSNotFound ? 0 : nil
                }
            }
            // UIKit's checker belongs to the main thread; the session runs the pass there already.
            return Thread.isMainThread ? check() : DispatchQueue.main.sync(execute: check)
        })
        #endif
    }
}
