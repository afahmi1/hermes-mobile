import XCTest

@testable import WakeCore

final class WakeTextTests: XCTestCase {
    func testNormalizeDropsCaseMarksAndAccents() {
        XCTAssertEqual(WakeText.normalize("  Hey, Prometheus!  "), "hey prometheus")
        XCTAssertEqual(WakeText.normalize("What\u{2019}s on, OK-day?"), "whats on ok day")
        XCTAssertEqual(WakeText.normalize("Olé Zoë"), "ole zoe")
        XCTAssertEqual(WakeText.normalize("..."), "")
    }

    func testSimilarityIgnoresSpaces() {
        XCTAssertEqual(WakeText.similarity("hey prometheus", "heypro metheus"), 1)
        XCTAssertEqual(WakeText.similarity("abc", "abd"), 2.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(WakeText.similarity("", ""), 0)
    }
}
