import Foundation

/// The second echo guard (docs/voice/CONTRACT.md "Phone behavior"): a final transcript that matches
/// the text the phone just spoke, at similarity 0.6 or more and 10 characters or more, is the phone
/// hearing itself and is dropped. Ported from the Hermes desktop app (voice-tts-echo.ts), itself a
/// port of Python's speech/voice_mode_transcript.is_tts_echo, with a faithful
/// difflib.SequenceMatcher(None, a, b).ratio() (autojunk included). Strings compare by Unicode
/// scalar, like Python str indexing.
enum VoiceEchoGuard {
    static let similarityThreshold = 0.6
    static let minLength = 10

    /// True when `transcript` looks like the phone's own speech (`spoken`) picked up by the mic.
    /// For long replies a transcript-sized window slides across the spoken text. Unlike the desktop,
    /// a transcript under 10 characters is never echo: the contract sets that floor for every
    /// match, so a genuine short "okay" after the reply said "Okay." is kept.
    static func isEcho(_ transcript: String, spoken: String, threshold: Double = similarityThreshold) -> Bool {
        let a = normalize(transcript)
        let b = normalize(spoken)
        guard a.count >= minLength, !b.isEmpty else { return false }
        if ratio(a, b) >= threshold { return true }
        guard a.count < b.count else { return false }
        for start in 0...(b.count - a.count) where ratio(a, Array(b[start..<(start + a.count)])) >= threshold {
            return true
        }
        return false
    }

    static func normalize(_ text: String) -> [Unicode.Scalar] {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
        return Array(collapsed.unicodeScalars)
    }

    /// difflib.SequenceMatcher(None, a, b).ratio() with isjunk=None and autojunk=True.
    static func ratio<T: Hashable>(_ a: [T], _ b: [T]) -> Double {
        let total = a.count + b.count
        guard total > 0 else { return 1 }
        var b2j: [T: [Int]] = [:]
        for (j, element) in b.enumerated() { b2j[element, default: []].append(j) }
        // autojunk: elements in more than 1% of a 200+ long b never seed a match (they still extend one).
        if b.count >= 200 {
            let ntest = b.count / 100 + 1
            for (element, indices) in b2j where indices.count > ntest { b2j[element] = nil }
        }

        func longestMatch(_ alo: Int, _ ahi: Int, _ blo: Int, _ bhi: Int) -> (Int, Int, Int) {
            var besti = alo, bestj = blo, bestsize = 0
            var j2len: [Int: Int] = [:]
            for i in alo..<ahi {
                var next: [Int: Int] = [:]
                for j in b2j[a[i]] ?? [] {
                    if j < blo { continue }
                    if j >= bhi { break }
                    let k = (j2len[j - 1] ?? 0) + 1
                    next[j] = k
                    if k > bestsize { besti = i - k + 1; bestj = j - k + 1; bestsize = k }
                }
                j2len = next
            }
            while besti > alo, bestj > blo, a[besti - 1] == b[bestj - 1] {
                besti -= 1; bestj -= 1; bestsize += 1
            }
            while besti + bestsize < ahi, bestj + bestsize < bhi, a[besti + bestsize] == b[bestj + bestsize] {
                bestsize += 1
            }
            return (besti, bestj, bestsize)
        }

        var matches = 0
        var queue = [(0, a.count, 0, b.count)]
        while let (alo, ahi, blo, bhi) = queue.popLast() {
            guard alo < ahi, blo < bhi else { continue }
            let (i, j, k) = longestMatch(alo, ahi, blo, bhi)
            guard k > 0 else { continue }
            matches += k
            if alo < i, blo < j { queue.append((alo, i, blo, j)) }
            if i + k < ahi, j + k < bhi { queue.append((i + k, ahi, j + k, bhi)) }
        }
        return 2 * Double(matches) / Double(total)
    }
}

/// The text the phone spoke lately, for the echo guard: sentences still playing or finished less than
/// `window` ms before the utterance being checked began. Echo needs audio coming out of the speaker.
struct VoiceSpokenMemory: Equatable {
    static let window = 3_000
    static let maxCharacters = 600

    private struct Entry: Equatable { var text: String; var startedMs: Int; var endedMs: Int? }
    private var entries: [Entry] = []

    mutating func started(_ text: String, at ms: Int) {
        entries.append(Entry(text: text, startedMs: ms, endedMs: nil))
        if entries.count > 8 { entries.removeFirst(entries.count - 8) }
    }

    /// Playback of everything started so far stopped at `ms` (finished, flushed or muted for good).
    mutating func stopped(at ms: Int) {
        for index in entries.indices where entries[index].endedMs == nil { entries[index].endedMs = ms }
    }

    /// The spoken text an utterance that began at `utteranceStartMs` could have picked up.
    func text(forUtteranceStartingAt utteranceStartMs: Int) -> String {
        let recent = entries.filter { entry in
            guard let ended = entry.endedMs else { return true }
            return ended >= utteranceStartMs - Self.window
        }
        let joined = recent.map(\.text).joined(separator: " ")
        return joined.count > Self.maxCharacters ? String(joined.suffix(Self.maxCharacters)) : joined
    }

    mutating func reset() { entries.removeAll() }
}
