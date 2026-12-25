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
        // A send clears the message box it came from, and these words never came from there. On the screen voice mode
        // starts only with an empty box. A conversation from Standby can find words of his in it: they stay, as they do
        // for a queued message, which asks no consent of its own, so that is asked here.
        let typed = !composerIsBlank
        if typed, !(await allowAI()) { return false }
        await send(text, fromQueue: typed, voiceSession: voiceSession, voiceTiming: timing)
        // Nobody waits for it any more: the Mac did not take it in time (`VoiceSession.notTaken`). A send that was not
        // confirmed goes out again when the chat is opened. This one must not, so its words go to the message box. Taking a
        // send back restores only what had been typed, or puts the words beside it: with nothing typed they are missing.
        if Task.isCancelled, !isRunning {
            if hasUnconfirmedSend { await Task { await cancelUnconfirmedSend() }.value }
            if composerIsBlank { draft = text }
            return false
        }
        return error == nil
    }

    var needsPerson: Bool { approval != nil || question != nil }

    /// Not a reply that only says that there is nothing to say (`Silence`).
    var replyHasText: Bool {
        guard let asked = items.lastIndex(where: { $0.kind == .user }) else { return false }
        return items[(asked + 1)...].contains { row in
            row.kind == .assistant && !Silence.visibleReply(row.text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var place: VoicePlace? { sessionId.map { VoicePlace(bot: profile, session: $0) } }

    func steerSpoken(_ text: String, voiceSession: String?) async -> Bool {
        await enqueue(text, mode: "steer", attachments: [], spoken: true, voiceSession: voiceSession)
    }

    func stopTurn() async { await stop() }

    var draftChat: (profile: String, session: String)? {
        guard runPhase == .idle, outgoing.isEmpty, let sessionId else { return nil }
        return (profile, sessionId)
    }
}

/// The chats of a conversation from Standby (docs/voice/STANDBY.md, section 8), with no screen open.
extension AppModel: VoiceConversationHost {
    var voiceAccount: String? { inboxAccount }

    func voiceBots() async -> [String] {
        guard API.shared.isSignedIn else { return [] }
        if bots.isEmpty { await refreshBots() }
        return bots.map(\.id)
    }

    func voiceChat(_ place: VoicePlace) async -> VoiceChat? {
        if let session = place.session { return opened(place.bot, session) }
        // A bot has one unsent new chat, and it may be on his screen with words in its message box. Those stay there, as
        // the next new chat's: the conversation then gets a chat of its own, made on the Mac first.
        let fresh = chat(for: ChatRef(profile: place.bot, sessionId: nil))
        if fresh.composerIsBlank, !fresh.isRunning { return fresh }
        guard let session = try? await API.shared.createSession(profile: place.bot, draftID: UUID()) else { return nil }
        return opened(place.bot, session)
    }

    func lastTurn(_ place: VoicePlace) -> Date? {
        guard let chat = openChats.first(where: { $0.1.place == place })?.1 else { return nil }
        return chat.isRunning ? Date() : chat.runStarted
    }

    /// The chat as its screen opens it: what was said there, and a turn already running in it.
    private func opened(_ bot: String, _ session: String) -> ChatModel {
        let chat = chat(for: ChatRef(profile: bot, sessionId: session))
        Task { await chat.load(quiet: true) }
        return chat
    }
}

extension ChatModel {
    /// Nothing of his is waiting in the message box.
    var composerIsBlank: Bool { draftIsBlank && draftAttachments.isEmpty }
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
