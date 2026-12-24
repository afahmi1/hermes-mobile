import XCTest

@testable import WakeCore

final class WakeMatcherTests: XCTestCase {
    private let phrase = "Hey Prometheus"

    func testMatchesOnlyAtTheStartOfAnUtterance() {
        let matcher = WakeMatcher(phrase: phrase, threshold: 0.8)
        XCTAssertEqual(matcher.match("hey prometheus")?.rest, "")
        XCTAssertNil(matcher.match("i told him hey prometheus is a name"))
        // A pause starts a new utterance, so the same words count again after one.
        var transcript = WakeTranscript(pauseMs: 800)
        XCTAssertNil(matcher.match(transcript.add("i told him", atMs: 1_000)))
        XCTAssertNil(matcher.match(transcript.add("i told him hey prometheus", atMs: 1_500)))
        transcript.reset()
        XCTAssertNil(matcher.match(transcript.add("i told him", atMs: 1_000)))
        XCTAssertNotNil(matcher.match(transcript.add("i told him hey prometheus", atMs: 2_000)))
    }

    func testGivesBackTheCommandInTheSameBreath() {
        let match = WakeMatcher(phrase: phrase, threshold: 0.8).match("hey promethius what's on my calendar today")
        XCTAssertEqual(match?.words, 2)
        XCTAssertEqual(match?.rest, "whats on my calendar today")
    }

    func testForgivesSpellingAndSplitWords() {
        let matcher = WakeMatcher(phrase: phrase, threshold: 0.8)
        XCTAssertNotNil(matcher.match("hey pro metheus"))
        XCTAssertNotNil(matcher.match("hay prometheus"))
    }

    func testRejectsNearMisses() {
        let matcher = WakeMatcher(phrase: phrase, threshold: 0.8)
        for text in ["hey prom", "promethazine", "pro meet us", "hey siri", "hey from the", "prometheus", "hey promise us", "hey", ""] {
            XCTAssertNil(matcher.match(text), text)
        }
    }

    func testEnrolledSpellingsAreAccepted() {
        let heard = ["hazelvax", "Hazel vex", "hey zorvax", "ax", "he is off", "", "hazelvax"]
        let variants = WakeEnrollment.variants(phrase: "hey zorvax", heard: heard)
        // Not the phrase itself, not a scrap or everyday words, nothing twice.
        XCTAssertEqual(variants, ["hazelvax", "hazel vex"])
        XCTAssertNil(WakeMatcher(phrase: "hey zorvax", threshold: 0.8).match("hazelvax turn on the lights"))
        let match = WakeMatcher(phrase: "hey zorvax", variants: variants, threshold: 0.8).match("hazelvax turn on the lights")
        XCTAssertEqual(match?.rest, "turn on the lights")
        XCTAssertEqual(match?.variant, "hazelvax")
    }

    func testPhraseCheck() {
        XCTAssertNil(WakePhraseCheck.problem("Hey Prometheus"))
        XCTAssertNil(WakePhraseCheck.problem("okay Zorvax"))
        XCTAssertEqual(WakePhraseCheck.problem(" ?! "), .empty)
        XCTAssertEqual(WakePhraseCheck.problem("hey max"), .tooShort(letters: 6))
        XCTAssertEqual(WakePhraseCheck.problem("hey r2d2 unit"), .hasNumbers)
        XCTAssertEqual(WakePhraseCheck.problem("there was nothing"), .tooCommon)
        XCTAssertEqual(WakePhraseCheck.problem("would you kindly answer the telephone"), .tooLong)
    }
}
