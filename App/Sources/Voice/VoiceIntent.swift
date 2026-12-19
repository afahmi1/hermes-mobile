import Foundation

/// What a finished utterance becomes (docs/voice/CONTRACT.md "Phone behavior"): a stop phrase alone
/// ends speech; "stop the task" or "cancel that" while a turn runs stops the turn; anything else while
/// a turn runs is a spoken steer; anything else is a new voice turn. The phrase lists and matching
/// rules are ported from the Hermes desktop app (apps/desktop/src/lib/voice-stop-word.ts).
enum VoiceIntent: Equatable, Sendable {
    /// Nothing to act on: empty, or no letters or digits.
    case ignore
    /// A stop phrase: stop the reply and keep listening.
    case stopSpeaking
    /// A goodbye ("bye", "end the conversation", "stop listening"): stop the reply and leave voice mode.
    case endVoice
    /// Stop the running turn with the existing stop. Voice mode goes on.
    case stopTask
    /// Words for the running turn, sent as a spoken steer.
    case steer(String)
    /// A new voice turn.
    case newTurn(String)

    /// Matches only when the WHOLE utterance is a stop phrase, so "stop the docker container" or
    /// "how do I stop a process" never stop anything.
    static let stopPhrases: [String] = [
        "stop", "stop listening", "stop it", "stop please", "please stop", "stop stop", "that is all",
        "that's all", "never mind", "nevermind", "end conversation", "end the conversation", "goodbye",
        "good bye", "bye", "cancel",
    ].map(normalize)

    /// Stop phrases that mean the conversation is over, not just this reply.
    static let goodbyePhrases: Set<String> = Set([
        "stop listening", "that is all", "that's all", "end conversation", "end the conversation",
        "goodbye", "good bye", "bye",
    ].map(normalize))

    /// Said while a turn runs, these stop the TASK. A bare "stop" or "cancel" only stops the speech.
    static let taskCancelPhrases: [String] = [
        "cancel that", "cancel it", "cancel the task", "stop that", "stop the task", "never mind",
        "nevermind", "forget it", "forget that", "scrap that", "abort", "abort that",
    ].map(normalize)

    /// Address prefixes stripped before matching ("hermes stop", "hey prometheus, stop"). The desktop
    /// list plus the app's own name.
    static let addressPrefixes = ["hey hermes", "hey prometheus", "hermes", "prometheus", "ok", "okay", "hey"]

    static func classify(_ transcript: String, turnRunning: Bool) -> VoiceIntent {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return .ignore }
        if turnRunning, isTaskCancel(text) { return .stopTask }
        if isStopCommand(text) {
            return candidates(normalize(text)).contains(where: goodbyePhrases.contains) ? .endVoice : .stopSpeaking
        }
        return turnRunning ? .steer(text) : .newTurn(text)
    }

    /// True when the entire utterance is a stop phrase, optionally addressed.
    static func isStopCommand(_ transcript: String) -> Bool {
        let normalized = normalize(transcript)
        guard !normalized.isEmpty else { return false }
        return candidates(normalized).contains(where: stopPhrases.contains)
    }

    /// True when the entire utterance is a task-cancel phrase, optionally addressed.
    static func isTaskCancel(_ transcript: String) -> Bool {
        let normalized = normalize(transcript)
        guard !normalized.isEmpty else { return false }
        return candidates(normalized).contains(where: taskCancelPhrases.contains)
    }

    /// Unicode-composed, lowercased, punctuation from any script turned into spaces, whitespace collapsed.
    static func normalize(_ text: String) -> String {
        let composed = text.precomposedStringWithCompatibilityMapping.lowercased()
        let spaced = punctuation.stringByReplacingMatches(
            in: composed, range: NSRange(composed.startIndex..., in: composed), withTemplate: " ")
        return spaced.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static let punctuation = try! NSRegularExpression(pattern: #"\p{P}+"#)

    private static func candidates(_ normalized: String) -> [String] {
        [normalized, stripAddress(normalized)]
    }

    private static func stripAddress(_ text: String) -> String {
        for prefix in addressPrefixes where text != prefix && text.hasPrefix(prefix + " ") {
            return String(text.dropFirst(prefix.count + 1)).trimmingCharacters(in: .whitespaces)
        }
        return text
    }
}
