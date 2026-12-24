import Foundation

/// Scores how well a typed phrase fits the output of a CTC speech model: one row per 80 ms with a log-probability for
/// every symbol. The model may split a word in many ways, in either case and with spaces of its own ("Pro|met|heus",
/// "fire bring er"), so only the letters count and every split of them is allowed at once.
///
/// The score compares the best way of saying the phrase with whatever the model likes best in the same rows, per
/// letter: 0 means the phrase is exactly what it heard, and each doubtful letter costs. That makes one threshold
/// usable for phrases of different length and for loud and quiet rooms.
public struct CtcPhrase: Sendable {
    public struct Hit: Sendable, Equatable {
        public let score: Float
        /// Rows the phrase takes up, end exclusive.
        public let start: Int
        public let end: Int
    }

    private struct Arc: Sendable { let from: Int, to: Int, symbol: Int }

    public let phrase: String
    public let letters: Int
    private let arcs: [Arc]
    private let length: Int
    /// Symbols that say nothing: the blank, a lone space and punctuation.
    private let silent: [Int]

    /// Nil when the phrase has no letters or the model cannot spell it. `vocabulary` is the model's symbols by number,
    /// words starting with "\u{2581}"; `blank` is the symbol for "nothing new".
    public init?(phrase: String, vocabulary: [Int: String], blank: Int) {
        let words = WakeText.words(phrase)
        self.phrase = words.joined(separator: " ")
        let text = Array(words.joined())
        letters = text.count
        length = text.count
        var arcs: [Arc] = []
        var silent = [blank]
        for (symbol, piece) in vocabulary.sorted(by: { $0.key < $1.key }) {
            let spelled = piece.lowercased().filter { $0.isLetter || $0.isNumber }.map { $0 }
            if spelled.isEmpty { silent.append(symbol) }
            guard !spelled.isEmpty, spelled.count <= text.count else { continue }
            for from in 0...(text.count - spelled.count) where Array(text[from..<(from + spelled.count)]) == spelled {
                arcs.append(Arc(from: from, to: from + spelled.count, symbol: symbol))
            }
        }
        self.arcs = arcs
        self.silent = silent
        var reachable: Set<Int> = [0]
        for position in 0..<length where reachable.contains(position) {
            for arc in arcs where arc.from == position { reachable.insert(arc.to) }
        }
        guard letters > 0, reachable.contains(length) else { return nil }
    }

    /// What the model would write for these rows. For enrollment: its own spelling of a phrase it does not know.
    public static func text(_ rows: [[Float]], vocabulary: [Int: String], blank: Int) -> String {
        var text = "", last = blank
        for values in rows {
            guard let symbol = values.indices.max(by: { values[$0] < values[$1] }) else { continue }
            if symbol != last, symbol != blank { text += vocabulary[symbol] ?? "" }
            last = symbol
        }
        return text.replacingOccurrences(of: "\u{2581}", with: " ").trimmingCharacters(in: .whitespaces)
    }

    /// The best place for the phrase in these rows, or nil when it does not fit.
    public func best(_ rows: [[Float]]) -> Hit? {
        struct Path { var score = -Float.infinity, start = 0, symbol = -1 }
        /// The two best paths that end at a position with different last symbols: a symbol that repeats needs a blank
        /// between, so its own path may not be the one it continues.
        struct Ends {
            var first = Path(), second = Path()
            mutating func add(_ path: Path) {
                if path.symbol == first.symbol {
                    if path.score > first.score { first = path }
                } else if path.score > first.score {
                    second = first
                    first = path
                } else if path.score > second.score { second = path }
            }
            func best(not symbol: Int) -> Path { first.symbol == symbol ? second : first }
        }
        var speaking = [Path](repeating: Path(), count: arcs.count)
        var resting = [Path](repeating: Path(), count: length + 1)
        var ends = [Ends](repeating: Ends(), count: length + 1)
        var best: Path?
        var bestEnd = 0
        for (row, values) in rows.enumerated() {
            let ceiling = values.max() ?? 0
            let quiet = silent.reduce(-Float.infinity) { max($0, $1 < values.count ? values[$1] : $0) } - ceiling
            // The phrase may start at any row.
            resting[0] = Path(score: 0, start: row, symbol: -1)
            var next = [Ends](repeating: Ends(), count: length + 1)
            for index in arcs.indices {
                let arc = arcs[index]
                var path = speaking[index]
                let before = ends[arc.from].best(not: arc.symbol), rest = resting[arc.from]
                if before.score > path.score { path = before }
                if rest.score > path.score { path = rest }
                path.score += values[arc.symbol] - ceiling
                path.symbol = arc.symbol
                speaking[index] = path
                next[arc.to].add(path)
            }
            for position in 1...length {
                var path = resting[position]
                if ends[position].first.score > path.score { path = ends[position].first }
                path.score += quiet
                path.symbol = -1
                resting[position] = path
            }
            ends = next
            if ends[length].first.score > (best?.score ?? -.infinity) {
                best = ends[length].first
                bestEnd = row + 1
            }
        }
        guard let best, best.score > -.infinity else { return nil }
        return Hit(score: best.score / Float(letters), start: best.start, end: bestEnd)
    }
}

/// A typed phrase together with the spellings enrollment added to it. The best of them counts.
public struct WakePhrase: Sendable {
    public let typed: String
    public let variants: [String]
    private let scorers: [CtcPhrase]

    /// Nil when the model cannot spell the typed phrase; variants it cannot spell are left out.
    public init?(typed: String, variants: [String] = [], vocabulary: [Int: String], blank: Int) {
        guard let main = CtcPhrase(phrase: typed, vocabulary: vocabulary, blank: blank) else { return nil }
        let others = variants.compactMap { CtcPhrase(phrase: $0, vocabulary: vocabulary, blank: blank) }
        self.typed = main.phrase
        self.variants = others.map(\.phrase)
        scorers = [main] + others
    }

    public func best(_ rows: [[Float]]) -> CtcPhrase.Hit? {
        scorers.compactMap { $0.best(rows) }.max { $0.score < $1.score }
    }
}
