import XCTest

@testable import WakeCore

final class CtcPhraseTests: XCTestCase {
    /// 0 blank, then a few pieces, some of them capitals, and a comma.
    private let vocabulary = [1: "\u{2581}he", 2: "y", 3: "\u{2581}He", 4: "\u{2581}", 5: "b", 6: "o", 7: "bo", 8: "h", 9: "e", 10: ",", 11: "\u{2581}no"]

    /// Rows in which the named symbols are nearly certain.
    private func rows(_ symbols: [Int], sure: Float = 0.99) -> [[Float]] {
        symbols.map { symbol in
            (0...11).map { $0 == symbol ? log(sure) : log((1 - sure) / 11) }
        }
    }

    func testScoresAnExactPhraseNearZeroWhateverTheSplit() throws {
        let phrase = try XCTUnwrap(CtcPhrase(phrase: "Hey, bo", vocabulary: vocabulary, blank: 0))
        // "he|y| |bo", "He|y|, |b|o", " |h|e|y| |bo" and, with the space missing, "He|y|bo".
        for said in [[0, 1, 2, 0, 4, 7, 0], [0, 3, 2, 10, 4, 5, 6, 0], [4, 8, 9, 0, 2, 0, 4, 7], [3, 2, 7]] {
            let hit = try XCTUnwrap(phrase.best(rows(said)))
            XCTAssertEqual(hit.score, 0, accuracy: 0.001, "\(said)")
        }
    }

    func testReportsWhereThePhraseIs() throws {
        let phrase = try XCTUnwrap(CtcPhrase(phrase: "hey", vocabulary: vocabulary, blank: 0))
        let hit = try XCTUnwrap(phrase.best(rows([11, 0, 0, 1, 1, 0, 2, 0, 11])))
        XCTAssertEqual([hit.start, hit.end], [3, 7])
    }

    func testPenalisesMissingAndOtherLetters() throws {
        let phrase = try XCTUnwrap(CtcPhrase(phrase: "hey bo", vocabulary: vocabulary, blank: 0))
        let exact = try XCTUnwrap(phrase.best(rows([1, 2, 4, 7]))).score
        let half = try XCTUnwrap(phrase.best(rows([1, 2, 0, 0]))).score
        let other = try XCTUnwrap(phrase.best(rows([11, 11, 0, 0]))).score
        XCTAssertGreaterThan(exact, half)
        XCTAssertGreaterThan(half, other)
    }

    func testRepeatedLetterNeedsAPause() throws {
        // "bb": the same symbol twice in a row is one letter, with a blank between it is two.
        let phrase = try XCTUnwrap(CtcPhrase(phrase: "bb", vocabulary: [1: "\u{2581}", 2: "b"], blank: 0))
        func rows(_ symbols: [Int]) -> [[Float]] { symbols.map { s in (0...2).map { $0 == s ? log(0.98) : log(0.01) } } }
        XCTAssertEqual(try XCTUnwrap(phrase.best(rows([1, 2, 0, 2]))).score, 0, accuracy: 0.001)
        XCTAssertLessThan(try XCTUnwrap(phrase.best(rows([1, 2, 2, 2]))).score, -1)
    }

    func testRejectsWhatItCannotSpell() {
        XCTAssertNil(CtcPhrase(phrase: "hey zoe", vocabulary: vocabulary, blank: 0))
        XCTAssertNil(CtcPhrase(phrase: "...", vocabulary: vocabulary, blank: 0))
    }

    func testAnEnrolledSpellingCountsLikeThePhrase() throws {
        let said = rows([11, 0, 5, 6])  // the model writes "no bo" when he says it
        let typed = try XCTUnwrap(WakePhrase(typed: "hey bo", vocabulary: vocabulary, blank: 0))
        let enrolled = try XCTUnwrap(WakePhrase(typed: "hey bo", variants: ["no bo", "zzz"], vocabulary: vocabulary, blank: 0))
        XCTAssertLessThan(try XCTUnwrap(typed.best(said)).score, -1)
        XCTAssertEqual(try XCTUnwrap(enrolled.best(said)).score, 0, accuracy: 0.001)
        XCTAssertEqual(enrolled.variants, ["no bo"])
        XCTAssertNil(WakePhrase(typed: "zoe", vocabulary: vocabulary, blank: 0))
    }

    func testWritesWhatTheModelHeard() {
        XCTAssertEqual(CtcPhrase.text(rows([0, 3, 3, 0, 2, 4, 5, 5, 0, 5, 6]), vocabulary: vocabulary, blank: 0), "Hey bbo")
        XCTAssertEqual(CtcPhrase.text([], vocabulary: vocabulary, blank: 0), "")
    }

    func testTooFewRowsIsNoMatch() throws {
        let phrase = try XCTUnwrap(CtcPhrase(phrase: "hey bo", vocabulary: vocabulary, blank: 0))
        XCTAssertNil(phrase.best(rows([1, 2])))
        XCTAssertNil(phrase.best([]))
    }
}