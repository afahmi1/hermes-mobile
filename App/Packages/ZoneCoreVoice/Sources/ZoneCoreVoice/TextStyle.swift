// by zayd/cold @ zayd.wtf
// Vendored from Zone (MIT) with changes; see App/Packages/ZoneCoreVoice/VENDORED.md.

import Foundation

/// How a transcript is shaped before insertion. Rule-based, no language model: the recognizer's
/// wording is preserved except for explicit hesitation tokens in every style.
/// Literal spellings remain intact while prose casing and punctuation follow the style.
public enum TextStyle: String, Codable, CaseIterable, Sendable {
    /// Caps and less punctuation: as recognized, without the final period. How people text.
    case casual
    /// All lowercase, commas and periods gone, questions keep their mark.
    case veryCasual
    /// As recognized, first letter capitalized, ends with a period.
    case formal
    /// Sentences end with an exclamation mark.
    case excited

    public var label: String {
        switch self {
        case .casual: return "casual"
        case .veryCasual: return "very casual"
        case .formal: return "formal."
        case .excited: return "excited!"
        }
    }

    /// Whether insertion may capitalize the start of a sentence when the field asks for it. Very
    /// casual is all lowercase by design, so the field's capitals must not undo it.
    public var allowsSentenceCapitals: Bool { self != .veryCasual }

    /// The style's text joined at the cursor: the style decides casing, the field only adds capitals
    /// where the style allows them.
    public func insertion(of transcript: String, contextBefore: String?, fieldCapitalizesSentences: Bool, personalWords: [String] = []) -> String {
        // Let the joiner decide sentence boundaries, but capitalize before restoring literals.
        // Otherwise a URL or mixed-case identifier at the beginning of a field gets modified.
        let capitalizes = fieldCapitalizesSentences && allowsSentenceCapitals &&
            TextJoiner.join(contextBefore: contextBefore, transcript: "a", capitalizeSentences: true).hasSuffix("A")
        let continues = Self.continuesSentence(contextBefore)
        var prepared = transform(transcript, capitalize: capitalizes, personalWords: personalWords,
                                 continuesSentence: continues)
        // Continuing mid-sentence: the model still capitalizes its first word ("And so..."), so
        // a second dictation after a stop read "...it works And so". Lower it when the text
        // before the cursor says a sentence is in progress and the word is plain English.
        if !capitalizes, continues {
            prepared.text = Self.lowercasingFirstWord(prepared.text, keeping: personalWords)
        }
        let joined: String
        if prepared.startsList, let contextBefore,
           contextBefore.reversed().prefix(while: { $0 != "\n" && $0 != "\r" }).contains(where: { !$0.isWhitespace }) {
            // An explicit list begins a new block. Existing blank/indented lines already provide
            // its boundary; do not add a second newline or rewrite text before the cursor.
            joined = "\n" + prepared.text
        } else {
            joined = prepared.suppressesLeadingSpace ? prepared.text : TextJoiner.join(
                contextBefore: contextBefore, transcript: prepared.text, capitalizeSentences: false)
        }
        return prepared.restore(joined)
    }

    public var next: TextStyle {
        let all = TextStyle.allCases
        let index = all.firstIndex(of: self) ?? 0
        return all[(index + 1) % all.count]
    }

    public func apply(_ text: String, personalWords: [String] = []) -> String {
        let prepared = transform(text, capitalize: allowsSentenceCapitals, personalWords: personalWords)
        return prepared.restore(prepared.text)
    }

    private func transform(_ text: String, capitalize: Bool, personalWords: [String],
                           continuesSentence: Bool = false) -> SpokenFormatting.Result {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let protected = ProtectedText(trimmed)
        // Casual drops the commas the recognizer adds at every breath. This runs before spoken
        // commands are expanded, so a comma said out loud ("comma") still lands.
        // Fillers go first there: "think, for um, lunch?" must be judged as the two-part
        // sentence it becomes, not as a three-item list, or a second pass changes it again.
        var source = self == .casual
            ? Self.droppingRecognizerCommas(Self.removingFillers(protected.masked)) : protected.masked
        // A misheard personal word ("Zade" for Zayd) takes the stored spelling before commands
        // and casing run; literal spans are already masked.
        if !personalWords.isEmpty {
            source = PersonalWordMatcher(words: personalWords, rank: Self.wordRank).correct(source)
        }
        var formatted = SpokenFormatting.process(source, personalWords: personalWords, continuesSentence: continuesSentence)
        // Hesitation cleanup is independent of presentation style. A formal message should
        // not retain "um" solely because it uses standard punctuation. Literal spans and
        // canonical personal terms were protected before this shared cleanup step.
        // Trimmed so a dropped leading comma (", see you") cannot leave a space where the
        // capital belongs.
        var out = Self.removingFillers(formatted.text).trimmingCharacters(in: .whitespacesAndNewlines)
        // Speech models trained on internet text write "IDK" for spoken "I don't know". A person
        // saying the words wants the words; spelling the letters gives lowercase "idk", kept.
        out = Self.idkExpression.stringByReplacingMatches(
            in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "I don't know")
        // Small models write the pronoun lowercase mid-sentence ("battery i want numbers").
        if self != .veryCasual { out = Self.capitalizingPronounI(out) }
        // "etc" is never a proper noun; models write "Etc" and "ETC" (literals already masked).
        out = Self.etcExpression.stringByReplacingMatches(
            in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "etc")
        formatted.refreshBoundaries(after: out)
        guard !out.isEmpty else { formatted.text = ""; return formatted }
        if capitalize, !protected.startsWithLiteral {
            out = Self.capitalizeFirst(out)
        }
        switch self {
        case .formal:
            if !protected.endsWithLiteral && !formatted.endsWithToken { out = Self.ensureEnding(out, with: ".") }
        case .excited:
            if !protected.endsWithLiteral && !formatted.endsWithToken { out = Self.ensureEnding(out, with: "!") }
        case .casual:
            out = Self.relaxedCasual(out)
            let end = Self.contentEnd(in: out)
            if end > out.startIndex {
                let last = out.index(before: end)
                // Preserve ellipses rather than removing one dot from them.
                if out[last] == ".", (last == out.startIndex || out[out.index(before: last)] != ".") {
                    out.remove(at: last)
                }
            }
        case .veryCasual:
            out = out.lowercased().replacingOccurrences(
                of: #"(?<!\.)[.,](?!\.)(?=\s|["'”’\)\]}]*$)"#,
                with: "", options: .regularExpression)
        }
        if self == .casual || self == .veryCasual {
            // Dropping a stray mark (" ." at the end, ". " at the start) must not leave its space
            // behind: the next dictation would join after it with a double space. Spoken newlines
            // are still placeholders here, so only real spaces go.
            out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if self != .veryCasual {
            out = Self.adjustingCase(afterSpokenMarks: formatted.tokens, in: out, personalWords: personalWords)
        }
        formatted.text = protected.restore(out)
        return formatted
    }

    /// A small texting vocabulary, not a rule for acronyms in general. Literal syntax and
    /// personal terms have already been masked, so their intentional casing stays intact.
    private static let casualAcronymWords = "smh|tbh|lol|lmao|rofl|idk|ikr|imo|imho|omg|btw|fwiw|brb|ttyl|ngl|wtf|omfg|lmk|nvm|istg|tldr|fyi"
    private static let casualAcronyms = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_'’\-])(?:"# + casualAcronymWords + #")(?![\p{L}\p{N}_'’\-])"#,
        options: [.caseInsensitive])
    private static let optionalOpeningComma = try! NSRegularExpression(
        pattern: #"^(okay|yeah|yep|smh|tbh|lol|lmao|idk|ikr|imo|imho|omg|btw|fwiw|ngl),([ \t]+)(?=(?:I|we|you|it|that|this)\b)"#,
        options: [.caseInsensitive])

    /// Texting has almost no commas. A sentence keeps its commas when they form a list (two or
    /// more short comma-separated items, with or without a closing "and"/"or"); otherwise a
    /// comma followed by a space goes, except where it carries meaning: between a day and a
    /// year ("November 1, 2026"), in digit groups (no space, untouched), and before a capitalized
    /// place or name ("Paris, France").
    static func droppingRecognizerCommas(_ text: String) -> String {
        guard text.contains(",") else { return text }
        var out = ""
        var sentence = ""
        func flush() {
            defer { sentence = "" }
            guard sentence.contains(",") else { out += sentence; return }
            if Self.isList(sentence) { out += sentence; return }
            out += Self.optionalCommaExpression.stringByReplacingMatches(
                in: sentence, range: NSRange(sentence.startIndex..., in: sentence), withTemplate: "")
        }
        for character in text {
            sentence.append(character)
            if character == "." || character == "?" || character == "!" || character == "\n" { flush() }
        }
        flush()
        return out
    }

    /// A comma plus space, unless a 4-digit year or a capitalized word (not "I", not a texting
    /// acronym such as "LOL", which casual lowers anyway) follows.
    private static let optionalCommaExpression = try! NSRegularExpression(
        pattern: #",(?=\s)(?!\s+\d{4}\b)(?!\s+(?!I\b)(?!(?i:"# + casualAcronymWords + #")(?![\p{L}\p{N}_'’\-]))\p{Lu})"#)

    /// Spoken asides that string together with commas but are not list items. Texting acronyms
    /// are asides too: "TBH, I don't care, LOL" is not a three-item list.
    private static let discourseWords: Set<String> = Set(["okay", "ok", "so", "yeah", "yep", "well", "honestly", "like",
        "right", "anyway", "basically", "actually", "fine", "great", "sure", "cool", "i think", "i mean", "you know", "hey", "hi"])
        .union(casualAcronymWords.split(separator: "|").map(String.init))

    private static func isList(_ sentence: String) -> Bool {
        let parts = sentence.components(separatedBy: ", ").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        }
        guard parts.count >= 2, let first = parts.first?.split(separator: " ").last.map(String.init),
              !discourseWords.contains(first), !discourseWords.contains(parts[0]) else { return false }
        let last = parts[parts.count - 1]
        let closes = last.hasPrefix("and ") || last.hasPrefix("or ") || last.contains(" and ") || last.contains(" or ")
        // Middle items are short; a list is three or more items, or two closed by and/or.
        let shortMiddle = parts.dropFirst().dropLast().allSatisfy { $0.split(separator: " ").count <= 3 }
        return shortMiddle && (parts.count >= 3 && (closes || parts.allSatisfy { $0.split(separator: " ").count <= 3 })
                               || (parts.count == 2 && closes && parts[1].split(separator: " ").count <= 5))
    }

    /// True when there is text before the cursor and it does not end a sentence.
    static func continuesSentence(_ contextBefore: String?) -> Bool {
        guard let contextBefore else { return false }
        let trimmed = contextBefore.trimmingCharacters(in: .whitespaces)
        guard let last = trimmed.last, !last.isNewline else { return false }
        return !".!?".contains(last)
    }

    static func lowercasingFirstWord(_ text: String, keeping personalWords: [String]) -> String {
        lowercasingFirstWord(text, keeping: personalWords, when: isPlainCommonWord)
    }

    /// Lowers the first word when it is capitalized prose ("And", not "NASA", "iPhone", "I'm",
    /// a personal word or a name) and `allowed` accepts its lowercase form.
    private static func lowercasingFirstWord(_ text: String, keeping personalWords: [String],
                                             when allowed: (String) -> Bool) -> String {
        guard let first = text.first, first.isUppercase else { return text }
        let word = String(text.prefix(while: { $0.isLetter || $0 == "'" || $0 == "’" }))
        guard word.count > 1, word.dropFirst().allSatisfy({ !$0.isUppercase }) else { return text } // NASA, iPhone
        let bare = word.lowercased()
        if bare == "i" || bare.hasPrefix("i'") || bare.hasPrefix("i’") { return text }
        if personalWords.contains(where: { $0.lowercased() == bare }) { return text }
        guard allowed(bare) else { return text } // Likely a name.
        return first.lowercased() + text.dropFirst()
    }

    /// The pronoun "I" and its contractions (i'm, i'll, i'd, i've) written in capitals, as a
    /// whole word only: never "i.e.", "iPhone", "Wi-Fi", a path or a handle.
    public static func capitalizingPronounI(_ text: String) -> String {
        pronounI.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "I")
    }

    private static let pronounI = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_'’\-./@#:])i(?=(?:['’](?:m|ll|d|ve)\b)?(?![\p{L}\p{N}_\-@/])(?!\.\p{L}))"#)

    private static let idkExpression = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_'’\-])IDK(?![\p{L}\p{N}_'’\-])"#)

    /// Ordinary English the dictionary writes in lowercase: "then", not "Paris" or "Monday".
    /// Vendored change: Zone also reads the list's own casing so "Paris" never counts. Without the
    /// list the host's `WordSource` decides: it should rank proper nouns as nil.
    static func isPlainCommonWord(_ word: String) -> Bool {
        guard let rank = wordRank(word), rank < 40_000 else { return false }
        return true
    }

    /// Words that are never names, so a capital on one after a spoken comma is always the
    /// recognizer's sentence guess. Other common words ("John" is "john" in the list) are only
    /// lowered when the recognizer also put its own sentence end around the spoken mark.
    private static let closedClassWords: Set<String> = [
        "a", "an", "the", "and", "but", "or", "nor", "so", "yet", "then", "because", "if", "when",
        "while", "although", "though", "unless", "since", "that", "which", "who", "whom", "whose",
        "what", "where", "why", "how", "this", "these", "those", "it", "it's", "its", "he", "she",
        "we", "they", "you", "me", "him", "her", "us", "them", "my", "your", "his", "our", "their",
        "is", "are", "was", "were", "be", "been", "am", "do", "does", "did", "have", "has", "had",
        "can", "could", "would", "should", "shall", "may", "might", "must", "not", "no", "yes",
        "to", "of", "in", "on", "at", "for", "with", "from", "by", "about", "as", "into", "like",
        "just", "also", "too", "maybe", "please", "there", "here", "now", "still", "even", "very",
        "really", "actually", "otherwise", "however", "therefore", "plus", "let's", "i'll", "we're",
        "you're", "they're", "that's", "there's", "he's", "she's", "we'll", "you'll", "don't",
        "didn't", "can't", "won't", "isn't", "wasn't", "okay", "ok", "well", "oh", "see"]

    /// After a spoken comma, semicolon or colon the next word continues the sentence, so a
    /// recognizer capital there comes down; after a spoken period, question mark or
    /// exclamation mark a new sentence starts with a capital. Literals are still masked, so a
    /// URL or code span after a mark keeps its spelling.
    private static func adjustingCase(afterSpokenMarks tokens: [SpokenFormatting.Token], in text: String,
                                      personalWords: [String]) -> String {
        guard tokens.contains(where: { [",", ";", ":", ".", "?", "!"].contains($0.value) }) else { return text }
        var out = ""
        var cursor = text.startIndex
        for (index, token) in tokens.enumerated() where [",", ";", ":", ".", "?", "!"].contains(token.value) {
            guard let marker = text.range(of: token.marker, range: cursor..<text.endIndex) else { continue }
            var wordStart = marker.upperBound
            // A spoken line break after the mark ("period new line next") still starts a sentence.
            var next = index + 1
            while true {
                while wordStart < text.endIndex, text[wordStart] == " " || text[wordStart] == "\t" {
                    wordStart = text.index(after: wordStart)
                }
                guard next < tokens.count, tokens[next].value.allSatisfy(\.isWhitespace),
                      text[wordStart...].hasPrefix(tokens[next].marker) else { break }
                wordStart = text.index(wordStart, offsetBy: tokens[next].marker.count)
                next += 1
            }
            let wordEnd = text[wordStart...].firstIndex(where: { !($0.isLetter || $0 == "'" || $0 == "’") }) ?? text.endIndex
            out += text[cursor..<wordStart]
            cursor = wordEnd
            let word = String(text[wordStart..<wordEnd])
            if ",;:".contains(token.value) {
                out += lowercasingFirstWord(word, keeping: personalWords) { bare in
                    closedClassWords.contains(bare)
                        || (token.followsRecognizerSentenceEnd && isPlainCommonWord(bare) && !givenNames.contains(bare))
                }
            } else {
                out += capitalizeFirst(word)
            }
        }
        out += text[cursor...]
        return out
    }

    private static let etcExpression = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_'’\-])(?:ETC|Etc)(?![\p{L}\p{N}_'’\-])"#)

    /// First names (the BSD propernames list, lowercased) that the word list also files as
    /// ordinary words ("john", "mark", "grace"): after a spoken comma a capital on one is kept.
    /// Names that are mostly verbs or function words ("will", "may") were left out.
    /// Vendored change: Zone reads given-names.txt from its bundle; the host supplies names here.
    static var givenNames: Set<String> { WordSource.current.givenNames }

    /// Vendored change: Zone ranks words with its bundled 1.2 MB word list (not vendored). The host
    /// supplies ranks through `WordSource`; with none, no word counts as ordinary English.
    static let wordRank: @Sendable (String) -> Int? = { word in WordSource.current.rank(word) }
    static let isCommonWord: @Sendable (String) -> Bool = { word in
        guard let rank = wordRank(word) else { return false }
        return rank < 40_000
    }

    private static func relaxedCasual(_ text: String) -> String {
        let source = text as NSString
        var pieces: [String] = []
        var cursor = 0
        for match in casualAcronyms.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            pieces.append(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            pieces.append(source.substring(with: match.range).lowercased())
            cursor = NSMaxRange(match.range)
        }
        pieces.append(source.substring(from: cursor))
        let lowered = pieces.joined()
        // Only a conversational opener followed by a subject loses its optional comma.
        // Lists, subordinate clauses, vocatives and explicit spoken comma tokens stay intact.
        return optionalOpeningComma.stringByReplacingMatches(
            in: lowered, range: NSRange(lowered.startIndex..., in: lowered), withTemplate: "$1$2")
    }

    /// Only explicit hesitation tokens, not conversational words such as "like", "well" or
    /// "so". Protected spans are already masked, and word boundaries include apostrophes and
    /// hyphens so a token inside a name or compound cannot disappear. Drawn-out "umm" and
    /// "uhh" are the same hesitation; "uh huh" and "uh oh" are answers, not hesitations.
    private static let fillerExpression = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_'’\-])(?:um+|ah|uh+(?![ \t]+(?:huh|oh)(?![\p{L}\p{N}_'’\-])))(?![\p{L}\p{N}_'’\-])"#,
        options: [.caseInsensitive])

    private static func removingFillers(_ text: String) -> String {
        let matches = fillerExpression.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        let source = text as NSString
        // Expand whitespace only around actual filler tokens. A regex that starts with optional
        // whitespace retries at every space in a long run even when no filler follows it.
        func isHorizontalSpace(_ value: unichar) -> Bool { value == 32 || value == 9 }
        let punctuation: Set<unichar> = [44, 59, 58, 46, 33, 63]
        var ranges: [NSRange] = []
        for match in matches {
            var start = match.range.location
            var end = NSMaxRange(match.range)
            while start > 0, isHorizontalSpace(source.character(at: start - 1)) { start -= 1 }
            if start > 0, source.character(at: start - 1) == 44 {
                start -= 1
                while start > 0, isHorizontalSpace(source.character(at: start - 1)) { start -= 1 }
            }
            while end < source.length, isHorizontalSpace(source.character(at: end)) { end += 1 }
            while end < source.length, punctuation.contains(source.character(at: end)) { end += 1 }
            while end < source.length, isHorizontalSpace(source.character(at: end)) { end += 1 }
            if let previous = ranges.last, start <= NSMaxRange(previous) {
                ranges[ranges.count - 1].length = max(NSMaxRange(previous), end) - previous.location
            } else {
                ranges.append(NSRange(location: start, length: end - start))
            }
        }
        var pieces: [String] = []
        var cursor = 0
        var lastOutput: Character?
        for range in ranges {
            let gap = source.substring(with: NSRange(location: cursor, length: range.location - cursor))
            pieces.append(gap)
            if let last = gap.last { lastOutput = last }
            cursor = NSMaxRange(range)
            let after = cursor < source.length
                ? source.substring(with: NSRange(location: cursor, length: min(2, source.length - cursor))).first : nil
            if lastOutput.map({ !$0.isWhitespace }) == true,
               after.map({ !$0.isWhitespace && !",.;:!?)]}".contains($0) }) == true {
                pieces.append(" ")
                lastOutput = " "
            }
        }
        pieces.append(source.substring(from: cursor))
        let out = pieces.joined()
        // An utterance consisting only of fillers and their punctuation has no content.
        if out.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).contains($0) }) {
            return ""
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func capitalizeFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        return String(first).uppercased() + text.dropFirst()
    }

    /// Sentence punctuation may sit inside closing quotes or brackets.
    private static func contentEnd(in text: String) -> String.Index {
        var end = text.endIndex
        let closers: Set<Character> = ["\"", "'", "”", "’", ")", "]", "}"]
        while end > text.startIndex, closers.contains(text[text.index(before: end)]) {
            end = text.index(before: end)
        }
        return end
    }

    private static func ensureEnding(_ text: String, with mark: String) -> String {
        let end = contentEnd(in: text)
        guard end > text.startIndex else { return text }
        let last = text.index(before: end)
        if ".!?…".contains(text[last]) {
            if mark == "!", text[last] == ".",
               last == text.startIndex || text[text.index(before: last)] != "." {
                var out = text
                out.replaceSubrange(last..<end, with: mark)
                return out
            }
            return text
        }
        // Without existing punctuation, append outside a closing quote/bracket. This avoids
        // changing the literal words inside a quotation; already-punctuated quotes stay intact.
        return text + mark
    }

    /// Mask syntax whose spelling/case carries meaning. No guesses about vocabulary or names.
    /// Markers are collision-free, uncased, and restored after punctuation and capitalization.
    private struct ProtectedText {
        let masked: String
        let literals: [String]
        let restorationExpression: NSRegularExpression
        let startsWithLiteral: Bool
        let endsWithLiteral: Bool

        private static let expression = try! NSRegularExpression(pattern: #"```[\s\S]*?(?:```|$)|`[^`\n]+`|(?m:^[\t ]*(?:let|var|const)\s+[A-Za-z_$][\w$]*\s*=[^\n]*)|(?<![A-Za-z0-9+.-])[A-Za-z][A-Za-z0-9+.-]*://[^\s<>"`]+|(?<![A-Za-z0-9.!#$%&'*+/=?^_`{|}~-])[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+|(?<![A-Za-z0-9.@-])(?:www\.(?:[A-Za-z0-9-]+\.)*[A-Za-z0-9-]+\.[A-Za-z]{2,}|(?:[A-Za-z0-9-]+\.)+(?i:com|org|net|edu|gov|io|dev|app|ai|co|wtf|xyz|tv|gg|sh|ly|fm|info|biz|me|uk|ca|de))(?![A-Za-z0-9-])(?:/[^\s<>"`]*)?|\b(?:[A-Za-z]\.){2,}|\b[a-z]+[A-Z][A-Za-z0-9]*\b|\b[A-Za-z][A-Za-z0-9]*_[A-Za-z0-9_]+\b|\b\d+(?:\.\d+)+\b|(?:~/|/)[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+"#)

        /// A bare domain with a path, "www.Example.com/Docs." (no scheme, no "@"). Its trailing
        /// sentence punctuation belongs to the prose, as for a URL. Without a path the
        /// expression already stops at the top-level domain; "a.m." keeps its last dot.
        private static func isBareDomain(_ candidate: Substring) -> Bool {
            !candidate.contains("@") && !candidate.contains("`") && candidate.contains(".") && candidate.contains("/") &&
                candidate.first.map({ $0.isLetter || $0.isNumber }) == true &&
                !candidate.contains(where: { $0.isWhitespace })
        }

        init(_ text: String) {
            // A fixed-length nonce avoids growing a prefix one character at a time when the
            // transcript itself contains a long run of private-use characters.
            // Letter-free, so the personal-word pass cannot rewrite part of a placeholder.
            let prefix = SpokenFormatting.placeholderPrefix(lead: "\u{E000}", avoiding: text)
            var cursor = text.startIndex
            var masked = ""
            var literals: [String] = []
            var starts = false
            var ends = false
            for match in Self.expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard var range = Range(match.range, in: text) else { continue }
                // URL/path terminal sentence punctuation belongs to the prose, not the literal.
                let candidate = text[range]
                if candidate.contains("://") || candidate.hasPrefix("/") || candidate.hasPrefix("~/") ||
                    Self.isBareDomain(candidate) {
                    while range.upperBound > range.lowerBound,
                          ".,;!".contains(text[text.index(before: range.upperBound)]) {
                        range = range.lowerBound..<text.index(before: range.upperBound)
                    }
                }
                guard !range.isEmpty else { continue }
                masked += text[cursor..<range.lowerBound]
                let marker = prefix + String(literals.count) + "\u{E001}"
                literals.append(String(text[range]))
                masked += marker
                if range.lowerBound == text.startIndex { starts = true }
                if range.upperBound == text.endIndex { ends = true }
                cursor = range.upperBound
            }
            masked += text[cursor...]
            self.masked = masked
            self.literals = literals
            restorationExpression = try! NSRegularExpression(
                pattern: NSRegularExpression.escapedPattern(for: prefix) + "([0-9]+)\u{E001}")
            startsWithLiteral = starts
            endsWithLiteral = ends
        }

        func restore(_ text: String) -> String {
            guard !literals.isEmpty else { return text }
            // One scan, rather than replacing each marker through the whole transcript.
            let source = text as NSString
            var pieces: [String] = []
            var cursor = 0
            restorationExpression.enumerateMatches(in: text, range: NSRange(location: 0, length: source.length)) { match, _, _ in
                guard let match, let index = Int(source.substring(with: match.range(at: 1))),
                      literals.indices.contains(index) else { return }
                pieces.append(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
                pieces.append(literals[index])
                cursor = NSMaxRange(match.range)
            }
            pieces.append(source.substring(from: cursor))
            return pieces.joined()
        }

    }
}
