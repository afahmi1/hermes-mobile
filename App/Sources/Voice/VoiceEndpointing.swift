import Foundation

enum VoiceReplyPace: String, CaseIterable, Identifiable, Sendable {
    case quick, natural, patient

    static let `default`: Self = .natural
    var id: String { rawValue }
    var label: String { rawValue.capitalized }

    var detail: String {
        switch self {
        case .quick: "Replies after a short pause."
        case .natural: "Gives you room for a natural pause."
        case .patient: "Waits longer while you gather your thoughts."
        }
    }

    func holdMs(for shape: VoiceEndpointing.Shape) -> Int {
        switch (self, shape) {
        case (.quick, .complete): 600
        case (.quick, .incomplete): 1_400
        case (.natural, .complete): 1_100
        case (.natural, .incomplete): 2_200
        case (.patient, .complete): 1_800
        case (.patient, .incomplete): 3_500
        }
    }

    /// Silence since the last voiced frame before the recognizer's own end-of-utterance may end a turn whose
    /// words read complete. A 700 ms pause produced up to 825 ms between voiced frames in the Mac probe.
    /// Leave room for the next frame at Natural; keep Quick short and Patient above Natural's full hold.
    var endOfUtteranceFloorMs: Int {
        switch self {
        case .quick: 500
        case .natural: 950
        case .patient: 1_200
        }
    }
}

/// End-of-turn timing, based on the Hermes desktop app's distinction between finished and trailing thoughts.
enum VoiceEndpointing {
    static let maxUtteranceMs = 30_000

    enum Shape: Equatable { case complete, incomplete }

    /// A trailing word that promises more: conjunctions, fillers, articles, prepositions, possessives.
    static let trailingIncomplete: Set<String> = [
        "a", "about", "actually", "after", "ah", "an", "and", "as", "at", "because", "before", "but", "by",
        "cause", "er", "erm", "for", "from", "hmm", "if", "in", "into", "is", "like", "mm", "my", "of", "on",
        "or", "our", "so", "than", "that", "the", "their", "then", "to", "uh", "um", "unless", "until", "was",
        "what", "when", "where", "which", "while", "with", "your",
    ]

    /// Opening words of a question or a command: whole once the speaker pauses, even unpunctuated.
    static let completeOpeners: Set<String> = [
        "are", "call", "can", "check", "could", "did", "do", "does", "find", "give", "how", "is", "open",
        "play", "read", "remind", "search", "send", "set", "should", "show", "start", "tell", "turn", "was",
        "what", "when", "where", "which", "who", "why", "will", "would",
    ]

    private static let sentenceEnd = try! NSRegularExpression(pattern: #"[.!?。！？]["'”’)\]]*$"#)
    private static let trailingContinuation = try! NSRegularExpression(pattern: #"[,;:\-–—…]$"#)
    private static let possessive = try! NSRegularExpression(pattern: #"[’']s\b"#)
    private static let wordSplit = try! NSRegularExpression(pattern: #"[^\p{L}\p{N}']+"#)

    static func words(_ text: String) -> [String] {
        let lower = text.lowercased()
        let stripped = possessive.stringByReplacingMatches(
            in: lower, range: NSRange(lower.startIndex..., in: lower), withTemplate: "")
        let spaced = wordSplit.stringByReplacingMatches(
            in: stripped, range: NSRange(stripped.startIndex..., in: stripped), withTemplate: " ")
        return spaced.split(separator: " ").map(String.init)
    }

    /// Does the live transcript read as a finished turn? A bare stop phrase reads as incomplete on
    /// purpose, so "Stop. Actually, ..." is not cut at the period.
    static func shape(_ transcript: String, isStopPhrase: (String) -> Bool = VoiceIntent.isStopCommand) -> Shape {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let spoken = words(text)
        guard let last = spoken.last, !isStopPhrase(text), !matches(trailingContinuation, text) else {
            return .incomplete
        }
        if trailingIncomplete.contains(last) { return .incomplete }
        return matches(sentenceEnd, text) || completeOpeners.contains(spoken[0]) ? .complete : .incomplete
    }

    /// Silence (ms) that ends the turn, given the latest live transcript. A fixed hold wins.
    static func holdMs(for transcript: String, pace: VoiceReplyPace = .default, fixedMs: Int? = nil,
                       isStopPhrase: (String) -> Bool = VoiceIntent.isStopCommand) -> Int {
        if let fixedMs { return fixedMs }
        return pace.holdMs(for: shape(transcript, isStopPhrase: isStopPhrase))
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

/// The same silence window used by the endpoint and the bar. The cap can shorten the last window, and so can the
/// recognizer's end-of-utterance.
struct VoiceSilenceHold: Equatable, Sendable {
    let startMs: Int
    let deadlineMs: Int

    func remaining(at nowMs: Int) -> Double {
        min(1, max(0, Double(deadlineMs - nowMs) / Double(max(1, deadlineMs - startMs))))
    }
}

/// Decides when one spoken utterance is over, at the earlier of two moments. One is the hold from
/// `VoiceEndpointing` after the last voiced moment, or the 30 second cap from the first. The other is the
/// recognizer's own end-of-utterance signal, which counts only while the words read complete and once the pace's
/// floor of silence has passed. Times are milliseconds on the session clock.
struct VoiceEndpointTracker: Equatable {
    var pace: VoiceReplyPace = .default
    private(set) var speechStartedMs: Int?
    private(set) var lastVoiceMs: Int?
    /// When the recognizer signalled end-of-utterance in this utterance. The next voiced frame takes it back.
    private(set) var endOfUtteranceMs: Int?
    var fixedHoldMs: Int?

    var isHearing: Bool { speechStartedMs != nil }

    mutating func voice(at nowMs: Int) {
        if speechStartedMs == nil { speechStartedMs = nowMs }
        lastVoiceMs = nowMs
        endOfUtteranceMs = nil
    }

    /// The recognizer reads him as finished. There is nothing to end before any voice was heard.
    mutating func endOfUtterance(at nowMs: Int) {
        guard isHearing else { return }
        endOfUtteranceMs = nowMs
    }

    /// True once the utterance has ended. Nothing has ended before any voice was heard.
    func hasEnded(at nowMs: Int, transcript: String) -> Bool {
        guard let hold = silenceHold(transcript: transcript) else { return false }
        return nowMs >= hold.deadlineMs
    }

    /// True when it has ended while the silence hold alone would still be waiting: the end-of-utterance rule
    /// ended it.
    func endedEarly(at nowMs: Int, transcript: String) -> Bool {
        guard let plain = holdDeadlineMs(transcript: transcript) else { return false }
        return nowMs < plain && hasEnded(at: nowMs, transcript: transcript)
    }

    func silenceHold(transcript: String) -> VoiceSilenceHold? {
        guard let last = lastVoiceMs, var deadline = holdDeadlineMs(transcript: transcript) else { return nil }
        if fixedHoldMs == nil, let signal = endOfUtteranceMs, VoiceEndpointing.shape(transcript) == .complete {
            deadline = min(deadline, max(signal, last + pace.endOfUtteranceFloorMs))
        }
        return VoiceSilenceHold(startMs: last, deadlineMs: deadline)
    }

    /// The hold on its own, as it was before the recognizer's signal counted: silence after the last voiced
    /// moment, or the cap.
    private func holdDeadlineMs(transcript: String) -> Int? {
        guard let start = speechStartedMs, let last = lastVoiceMs else { return nil }
        let holdMs = VoiceEndpointing.holdMs(for: transcript, pace: pace, fixedMs: fixedHoldMs)
        return min(last + holdMs, start + VoiceEndpointing.maxUtteranceMs)
    }

    mutating func reset() {
        speechStartedMs = nil
        lastVoiceMs = nil
        endOfUtteranceMs = nil
    }
}
