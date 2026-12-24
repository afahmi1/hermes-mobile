import Foundation

/// Text handling shared by the matcher, enrollment and the phrase check. Everything works on lower-case words made of
/// letters and digits, the form the recognizer writes.
public enum WakeText {
    /// "Hey, Prometheus!" -> "hey prometheus". Apostrophes join ("what's" -> "whats"); any other mark separates.
    public static func normalize(_ text: String) -> String { words(text).joined(separator: " ") }

    public static func words(_ text: String) -> [String] {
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

    /// Insertions, deletions and substitutions between two strings.
    public static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let change = previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
                current[j] = min(change, previous[j] + 1, current[j - 1] + 1)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    /// 1 for the same letters, 0 for nothing in common; spaces do not count.
    public static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(a.filter { $0 != " " }), y = Array(b.filter { $0 != " " })
        let longest = max(x.count, y.count)
        return longest == 0 ? 0 : 1 - Double(editDistance(x, y)) / Double(longest)
    }
}
