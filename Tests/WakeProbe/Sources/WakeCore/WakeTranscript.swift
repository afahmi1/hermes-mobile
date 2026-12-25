import Foundation

/// Follows the recognizer's growing text and gives back the part that belongs to the current utterance. Voice activity
/// ends an utterance at a clear silence; in a noisy room it may not notice the silence, but no new words for `pauseMs`
/// says the same thing.
public struct WakeTranscript: Sendable {
    public let pauseMs: Int
    private var text = ""
    private var start = 0
    private var last: Int?

    public init(pauseMs: Int = 800) { self.pauseMs = pauseMs }

    /// `text` is everything since the recognizer was reset, `ms` the audio it has been given so far.
    public mutating func add(_ text: String, atMs ms: Int) -> String {
        if !text.hasPrefix(self.text) {
            start = 0
        } else if let last, ms - last >= pauseMs, text.count > self.text.count {
            start = self.text.count
        }
        if text != self.text { last = ms }
        self.text = text
        return String(text.dropFirst(start)).trimmingCharacters(in: .whitespaces)
    }

    public mutating func reset() {
        text = ""
        start = 0
        last = nil
    }
}

/// Turns what a model wrote for a few recordings of the phrase into spellings to accept, for phrases it cannot spell:
/// a made-up name comes out as other words, but as much the same other words each time the same person says it.
public enum WakeEnrollment {
    /// Shorter than this share of the phrase's letters is a recording the model mostly missed.
    public static let shortest = 0.6

    /// A spelling has to pass the same check as a typed phrase: a scrap or a few everyday words would fire on ordinary
    /// talk, and a recording that came out that way teaches nothing.
    public static func variants(phrase: String, heard: [String]) -> [String] {
        let phrase = WakeText.normalize(phrase)
        let letters = phrase.filter { $0 != " " }.count
        var variants: [String] = []
        for text in heard.map(WakeText.normalize) where text != phrase && !variants.contains(text) {
            let count = text.filter { $0 != " " }.count
            if WakePhraseCheck.problem(text) == nil, Double(count) >= shortest * Double(letters), count <= letters * 2 { variants.append(text) }
        }
        return variants
    }
}
