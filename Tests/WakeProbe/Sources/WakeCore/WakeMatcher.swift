import Foundation

/// Looks for the wake phrase at the start of what the recognizer wrote. The recognizer misspells names, so the
/// comparison is on letters and allows some to differ, and a phrase can carry accepted variants (`WakeEnrollment`).
public struct WakeMatcher: Sendable {
    public struct Match: Sendable, Equatable {
        /// The accepted spelling that matched and how close it was, 0 to 1.
        public let variant: String
        public let score: Double
        /// Words of the transcript the phrase took up, and what was said after them.
        public let words: Int
        public let rest: String
    }

    public let phrase: String
    public let variants: [String]
    public let threshold: Double

    public init(phrase: String, variants: [String] = [], threshold: Double) {
        self.phrase = WakeText.normalize(phrase)
        var all = [self.phrase]
        for variant in variants.map(WakeText.normalize) where !variant.isEmpty && !all.contains(variant) { all.append(variant) }
        self.variants = all
        self.threshold = threshold
    }

    /// The best match at the start of the text, or nil when nothing reaches the threshold.
    public func match(_ transcript: String) -> Match? {
        guard let best = best(transcript), best.score >= threshold else { return nil }
        return best
    }

    /// The best place anywhere in the text, to measure what "only at the start" is worth.
    public func bestAnywhere(_ transcript: String) -> Match? {
        let words = WakeText.words(transcript)
        return words.indices.compactMap { best(words[$0...].joined(separator: " ")) }.max { $0.score < $1.score }
    }

    /// The best-scoring opening words whatever their score, for tuning.
    public func best(_ transcript: String) -> Match? {
        let words = WakeText.words(transcript)
        var best: Match?
        for variant in variants {
            let limit = min(words.count, variant.split(separator: " ").count + 3)
            guard limit > 0 else { continue }
            for count in 1...limit {
                let score = WakeText.similarity(words.prefix(count).joined(), variant)
                if score > (best?.score ?? -1) {
                    best = Match(variant: variant, score: score, words: count,
                                 rest: words.dropFirst(count).joined(separator: " "))
                }
            }
        }
        return best
    }
}
