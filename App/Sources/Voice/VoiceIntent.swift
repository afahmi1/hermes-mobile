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

/// Keeps the wake phrase out of his first message. The audio handed to a conversation starts 200 ms before the phrase
/// ended (docs/voice/STANDBY.md, section 8), so the recognizer hears the end of it and sometimes makes a word of that
/// ("yes", "theus"). Two rules:
/// - Voice in the first two voice-activity frames is the end of the phrase, not speech. If he then pauses, the words
///   heard before the pause came from the phrase, whatever words they are. A word counts as heard before the pause once
///   another quiet frame has followed it: his own first word can come in a frame that still reads as silence.
/// - If he talks straight on there is no pause to go by. Then the phrase, or the end of it, goes by its spelling.
struct VoiceWakeTail: Equatable {
    /// Two frames of 256 ms: the 200 ms before the phrase's end and as much again for its echo and a late estimate.
    static let endMs = 512

    private let phrases: [String]
    private var passedMs = 0
    private var phraseWords = 0
    private var wordsAtLastPause = 0
    /// He is talking: his first words have begun.
    private(set) var isOver = false

    /// The typed phrase, and the spellings the model gave his voice when he taught it.
    init(phrases: [String]) { self.phrases = phrases.map(VoiceIntent.normalize).filter { !$0.isEmpty } }

    /// One voice-activity frame, with the words heard so far. True when it is him talking.
    mutating func frame(voiced: Bool, durationMs: Int, heard: String) -> Bool {
        passedMs += durationMs
        if !isOver {
            if !voiced { (phraseWords, wordsAtLastPause) = (wordsAtLastPause, heard.split(whereSeparator: \.isWhitespace).count) }
            isOver = voiced && passedMs > Self.endMs
        }
        return voiced && isOver
    }

    /// The recognizer says speech began. True when that is him: the end of the phrase has passed.
    mutating func began() -> Bool {
        isOver = isOver || passedMs >= Self.endMs
        return isOver
    }

    /// The words without the phrase at their start.
    func trim(_ text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).dropFirst(phraseWords)
        return words.dropFirst(spelled(words.map(String.init))).joined(separator: " ")
    }

    /// How many of the first words spell the phrase or the end of it.
    private func spelled(_ words: [String]) -> Int {
        let heard = words.prefix(4).map(Self.letters)
        for phrase in phrases {
            let parts = phrase.split(separator: " ").map(String.init)
            let ends = parts.indices.map { parts[$0...].joined() }  // "heyprometheus", "prometheus"
            for count in heard.indices.map({ $0 + 1 }) {
                let start = heard.prefix(count).joined()
                guard start.count >= 4 else { continue }
                if ends.contains(start) || parts.last?.hasSuffix(start) == true { return count }
                // A recognizer that misspells a name mostly changes its vowels ("apromethus").
                let bones = Self.consonants(start)
                if bones.count >= 4, ends.contains(where: { Self.consonants($0) == bones && abs($0.count - start.count) <= 2 }) { return count }
            }
        }
        return 0
    }

    private static func letters(_ word: String) -> String { VoiceIntent.normalize(word).filter { $0.isLetter || $0.isNumber } }
    private static func consonants(_ word: String) -> String { word.filter { !"aeiou".contains($0) } }
}
