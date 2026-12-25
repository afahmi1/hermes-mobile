import Foundation

/// Text handling shared by CTC scoring, enrollment and the phrase check. Everything works on lower-case words made of
/// letters and digits, the form the recognizer writes.
enum WakeText {
    /// "Hey, Prometheus!" -> "hey prometheus". Apostrophes join ("what's" -> "whats"); any other mark separates.
    static func normalize(_ text: String) -> String { words(text).joined(separator: " ") }

    static func words(_ text: String) -> [String] {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX")).lowercased()
        var words: [String] = []
        var word = ""
        for character in folded {
            if character.isLetter || character.isNumber {
                word.append(character)
            } else if character == "'" || character == "\u{2019}" {
                continue
            } else if !word.isEmpty {
                words.append(word)
                word = ""
            }
        }
        if !word.isEmpty { words.append(word) }
        return words
    }

}

/// What to say about a wake phrase someone typed, before it is accepted. The limits come from the probe
/// (Tests/WakeProbe, report table "False accepts by phrase length"): on read speech, phrases under eight letters fired
/// many times more often than longer ones, whatever the words.
enum WakePhraseCheck {
    enum Problem: Sendable, Equatable {
        case empty
        /// The speech model writes numbers as words.
        case hasNumbers
        case tooShort(letters: Int)
        /// Longer than a look can hear.
        case tooLong
        /// Nothing in it but everyday words, which turn up in ordinary talk.
        case tooCommon
        case unspellable
    }

    static let fewestLetters = 8
    static let mostLetters = 24

    static func problem(_ typed: String) -> Problem? {
        let words = WakeText.words(typed)
        let letters = words.reduce(0) { $0 + $1.count }
        if words.contains(where: { $0.contains(where: \.isNumber) }) { return .hasNumbers }
        if letters == 0 { return .empty }
        if letters < fewestLetters { return .tooShort(letters: letters) }
        if letters > mostLetters { return .tooLong }
        if words.allSatisfy(everyday.contains) { return .tooCommon }
        return nil
    }

    /// The CTC scorer accepts any legal split of the letters, rather than only the tokenizer's favorite split.
    static func problem(_ typed: String, vocabulary: [Int: String], blank: Int) -> Problem? {
        if let problem = problem(typed) { return problem }
        return CtcPhrase(phrase: typed, vocabulary: vocabulary, blank: blank) == nil ? .unspellable : nil
    }

    /// Greetings and the most used words of English, without apostrophes.
    static let everyday = Set("""
        hey hi hello okay ok oh ah so well please thanks yes no yeah not
        the be to of and a in that have i it for on with he as you do at this but his by from they we say her she or an will
        my one all would there their what up out if about who get which go me when make can like time just him know take
        people into year your good some could them see other than then now look only come its over think also back after use
        two how our work first way even new want because any these give day most us is was are were been has had did does
        said went got made more very much many here where why those too down off again before between under never always
        something nothing everything thing things really right left little long great old big next last few same own
        im youre dont cant didnt thats its theres whats lets ill ive wont isnt wasnt
        morning night today tomorrow tonight everybody everyone somebody someone anybody anyone
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
/// Scores how well a typed phrase fits the output of a CTC speech model: one row per 80 ms with a log-probability for
/// every symbol. The model may split a word in many ways, in either case and with spaces of its own ("Pro|met|heus",
/// "fire bring er"), so only the letters count and every split of them is allowed at once.
///
/// The score compares the best way of saying the phrase with whatever the model likes best in the same rows, per
/// letter: 0 means the phrase is exactly what it heard, and each doubtful letter costs. That makes one threshold
/// usable for phrases of different length and for loud and quiet rooms.
struct CtcPhrase: Sendable {
    struct Hit: Sendable, Equatable {
        let score: Float
        /// Rows the phrase takes up, end exclusive.
        let start: Int
        let end: Int
    }

    private struct Arc: Sendable { let from: Int, to: Int, symbol: Int }

    let phrase: String
    let letters: Int
    private let arcs: [Arc]
    private let length: Int
    /// Symbols that say nothing: the blank, a lone space and punctuation.
    private let silent: [Int]
    private let highestSymbol: Int

    /// Nil when the phrase has no letters or the model cannot spell it. `vocabulary` is the model's symbols by number,
    /// words starting with "\u{2581}"; `blank` is the symbol for "nothing new".
    init?(phrase: String, vocabulary: [Int: String], blank: Int) {
        let words = WakeText.words(phrase)
        self.phrase = words.joined(separator: " ")
        let text = Array(words.joined())
        letters = text.count
        length = text.count
        guard !text.isEmpty, blank >= 0 else { return nil }
        var arcs: [Arc] = []
        var silent = [blank]
        for (symbol, piece) in vocabulary.sorted(by: { $0.key < $1.key }) where symbol >= 0 && symbol != blank && piece != "<unk>" {
            let spelled = piece.lowercased().filter { $0.isLetter || $0.isNumber }.map { $0 }
            if spelled.isEmpty { silent.append(symbol) }
            guard !spelled.isEmpty, spelled.count <= text.count else { continue }
            for from in 0...(text.count - spelled.count) where Array(text[from..<(from + spelled.count)]) == spelled {
                arcs.append(Arc(from: from, to: from + spelled.count, symbol: symbol))
            }
        }
        self.arcs = arcs
        self.silent = silent
        highestSymbol = max(silent.max() ?? blank, arcs.map(\.symbol).max() ?? blank)
        var reachable: Set<Int> = [0]
        for position in 0..<length where reachable.contains(position) {
            for arc in arcs where arc.from == position { reachable.insert(arc.to) }
        }
        guard letters > 0, reachable.contains(length) else { return nil }
    }

    /// What the model would write for these rows. For enrollment: its own spelling of a phrase it does not know.
    static func text(_ rows: [[Float]], vocabulary: [Int: String], blank: Int) -> String {
        var text = "", last = blank
        for values in rows {
            guard let symbol = values.indices.max(by: { values[$0] < values[$1] }) else { continue }
            if symbol != last, symbol != blank {
                guard let piece = vocabulary[symbol], piece != "<unk>" else { return "" }
                text += piece
            }
            last = symbol
        }
        return text.replacingOccurrences(of: "\u{2581}", with: " ").trimmingCharacters(in: .whitespaces)
    }

    /// The best place for the phrase in these rows, or nil when it does not fit.
    func best(_ rows: [[Float]]) -> Hit? {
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
            guard values.count > highestSymbol, let ceiling = values.max(), ceiling.isFinite else { return nil }
            let quiet = silent.reduce(-Float.infinity) { max($0, values[$1]) } - ceiling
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

/// Compiles the typed phrase and its variants. Index 0 always means the typed phrase, even if a variant is skipped.
struct WakePhrase: Sendable {
    private let scorers: [(variant: Int, phrase: CtcPhrase)]

    init?(typed: String, variants: [String] = [], vocabulary: [Int: String], blank: Int) {
        guard let main = CtcPhrase(phrase: typed, vocabulary: vocabulary, blank: blank) else { return nil }
        scorers = [(0, main)] + variants.enumerated().compactMap { index, variant in
            CtcPhrase(phrase: variant, vocabulary: vocabulary, blank: blank).map { (index + 1, $0) }
        }
    }

    func best(_ rows: [[Float]]) -> (variant: Int, hit: CtcPhrase.Hit)? {
        var best: (variant: Int, hit: CtcPhrase.Hit)?
        for scorer in scorers {
            guard let hit = scorer.phrase.best(rows), hit.score > (best?.hit.score ?? -.infinity) else { continue }
            best = (scorer.variant, hit)
        }
        return best
    }
}

/// Decides when a teaching take is over: he spoke and went quiet, or the time is up. It looks at loudness only, against
/// the loudest and quietest moments of the same take. Getting it wrong costs a second of waiting and nothing else: the
/// detector finds the words inside the take with its own voice model.
struct WakeTakeEnd: Sendable {
    static let longest = 3.0
    static let quietToEnd = 0.6
    /// Speech stands at least this many dB above the quietest moment.
    static let rise = 12.0
    /// Shorter than this is a knock, or his tap on the glass.
    static let shortest = 0.2
    /// 20 ms at a time.
    private static let step = 320

    private var pending: [Float] = []
    private var floor = Double.infinity, peak = -Double.infinity
    private var steps = 0, loud = 0, quiet = 0

    /// He said something, as far as loudness can tell.
    var spoke: Bool { Self.seconds(loud) >= Self.shortest }

    /// The next piece of the take, 16 kHz, any size. True once the take is over.
    mutating func add(_ samples: [Float]) -> Bool {
        pending += samples
        var from = 0
        defer { pending.removeFirst(from) }
        while !isOver, from + Self.step <= pending.count {
            hear(pending[from..<(from + Self.step)])
            from += Self.step
        }
        return isOver
    }

    private var isOver: Bool { Self.seconds(steps) >= Self.longest || (spoke && Self.seconds(quiet) >= Self.quietToEnd) }

    private mutating func hear(_ samples: ArraySlice<Float>) {
        steps += 1
        let power = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
        // Exact silence is minus infinity, next to which every sound would look like speech.
        let level = max(-70, 10 * log10(Double(max(power, 1e-12))))
        floor = min(floor, level)
        peak = max(peak, level)
        if peak - floor >= Self.rise, level >= max(floor + Self.rise / 2, peak - 20) {
            loud += 1
            quiet = 0
        } else if spoke {
            quiet += 1
        }
    }

    private static func seconds(_ steps: Int) -> Double { Double(steps * step) / Double(WakeGate.sampleRate) }
}

/// Teaching (docs/voice/STANDBY.md, section 7): the wake model spells what each take said, and a spelling that is like the
/// typed phrase becomes another way to wake the phone.
enum WakeEnrollment {
    /// Why a take taught nothing.
    enum Refusal: Equatable, Sendable {
        /// No voice in it.
        case nothingHeard
        /// Words, but not the phrase: talk nearby, or he said something else.
        case unlike
        /// Nothing that can be a wake phrase. `spell` keeps the problem to itself, so it is nil for a take from there.
        case unusable(WakePhraseCheck.Problem?)
    }

    enum Outcome: Equatable, Sendable {
        /// A new spelling: the phone listens for it too.
        case learned(String)
        /// As he typed it, or as an earlier take spelled it: a good take with nothing to add.
        case known(String)
        case refused(Refusal)

        /// What a good take was spelled as.
        var spelling: String? {
            switch self {
            case .learned(let spelling), .known(let spelling): return spelling
            case .refused: return nil
            }
        }
    }

    /// The least likeness a spelling needs. Measured with the app's own files (`Tests/WakeProbe/run-app.sh`, check
    /// "teaching"): of 172 takes of the spike's four phrases in ten `say` voices it keeps 96.5%, and of 975 spellings of
    /// people reading aloud, held against each phrase, 0.8%. A little higher and made-up names begin to drop out.
    static let leastLikeness = 0.44

    /// What one take gives, next to the spellings `known` so far. `heard` is what `spell` answered: nil for silence, and
    /// nil too for words that fail the phrase check. `spoke` (`WakeTakeEnd`) tells these two apart.
    static func outcome(phrase: String, known: [String] = [], heard: String?, spoke: Bool = true,
                        problem: (String) -> WakePhraseCheck.Problem? = WakePhraseCheck.problem) -> Outcome {
        let typed = WakeText.normalize(phrase), spelling = WakeText.normalize(heard ?? "")
        if spelling.isEmpty { return .refused(spoke ? .unusable(nil) : .nothingHeard) }
        if spelling == typed || known.contains(spelling) { return .known(spelling) }
        if let problem = problem(spelling) { return .refused(.unusable(problem)) }
        // Not a fragment, and not the phrase with more talk around it.
        let count = spelling.filter(\.isLetter).count, letters = typed.filter(\.isLetter).count
        guard count * 5 >= letters * 3, count <= letters * 2, likeness(spelling, typed) >= leastLikeness else { return .refused(.unlike) }
        return .learned(spelling)
    }

    static func variants(phrase: String, heard: [String], vocabulary: [Int: String], blank: Int) -> [String] {
        variants(phrase: phrase, heard: heard) { WakePhraseCheck.problem($0, vocabulary: vocabulary, blank: blank) }
    }

    /// The default accepts takes from `spell`, which has already run the model vocabulary check.
    static func variants(phrase: String, heard: [String], problem: (String) -> WakePhraseCheck.Problem? = WakePhraseCheck.problem) -> [String] {
        heard.reduce(into: []) { known, take in
            if case .learned(let spelling) = outcome(phrase: phrase, known: known, heard: take, problem: problem) { known.append(spelling) }
        }
    }

    /// How alike two phrases sound, judged by their letters: 1 for the same, 0 for nothing in common. The model writes a
    /// name it does not know as words that sound like it ("hey zorvax" as "days or vs"), so it compares rough sounds. A
    /// vowel for another vowel, or a consonant for one close to it, is half an error; anything else is a whole one.
    static func likeness(_ one: String, _ other: String) -> Double {
        let a = sounds(one), b = sounds(other)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var row = (0...b.count).map(Double.init)
        for (i, x) in a.enumerated() {
            var next = [Double(i + 1)]
            for (j, y) in b.enumerated() { next.append(min(row[j] + error(x, y), row[j + 1] + 1, next[j] + 1)) }
            row = next
        }
        return 1 - row[b.count] / Double(max(a.count, b.count))
    }

    private static let vowels = Set<Character>("aeiouy")
    private static let near = ["td", "kg", "mn", "bp", "bf", "pf", "rlw"].map(Set<Character>.init)
    /// In this order.
    private static let sameSound = [("ph", "f"), ("ck", "k"), ("sh", "s"), ("ch", "k"), ("th", "t"), ("wh", "w"), ("qu", "kw"), ("x", "ks"),
                                    ("ce", "se"), ("ci", "si"), ("cy", "sy"), ("c", "k"), ("q", "k"), ("z", "s"), ("v", "f"), ("j", "g")]

    private static func error(_ x: Character, _ y: Character) -> Double {
        if x == y { return 0 }
        return (vowels.contains(x) && vowels.contains(y)) || near.contains { $0.contains(x) && $0.contains(y) } ? 0.5 : 1
    }

    /// "Hey Zorvax" -> "heysorfaks".
    private static func sounds(_ text: String) -> [Character] {
        let single = WakeText.words(text).joined().filter(\.isLetter).reduce(into: "") { if $0.last != $1 { $0.append($1) } }
        return Array(sameSound.reduce(single) { $0.replacingOccurrences(of: $1.0, with: $1.1) })
    }
}
