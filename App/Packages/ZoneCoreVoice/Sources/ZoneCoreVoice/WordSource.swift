// Written for Prometheus; not part of Zone. See VENDORED.md.

import Foundation

/// What counts as ordinary English for `TextStyle` and `PersonalWordMatcher`.
///
/// Zone answers this from a bundled 1.2 MB frequency list and a first-names list. Neither list is
/// vendored here, so by default no word has a rank and no name is known. The host app can supply
/// its own source (for example a system dictionary check that reports known words as common).
public struct WordSource: Sendable {
    /// The word's frequency rank (0 = most common), nil when unknown.
    public var rank: @Sendable (String) -> Int?
    /// Lowercased first names that are also ordinary words ("mark", "grace").
    public var givenNames: Set<String>

    public init(rank: @escaping @Sendable (String) -> Int?, givenNames: Set<String> = []) {
        self.rank = rank
        self.givenNames = givenNames
    }

    /// No dictionary: every word is unknown.
    public static let none = WordSource(rank: { _ in nil })

    private static let lock = NSLock()
    nonisolated(unsafe) private static var stored = WordSource.none

    /// The source the text pass reads. Set once at launch; reads are locked.
    public static var current: WordSource {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
