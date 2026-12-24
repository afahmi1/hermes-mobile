import XCTest

@testable import WakeCore

final class WakeGateTests: XCTestCase {
    private func steps(_ gate: inout WakeGate, _ probabilities: [Float]) -> [WakeGate.Step] { probabilities.map { gate.step($0) } }

    func testOpensFeedsAndClosesAfterTheHangover() {
        var gate = WakeGate(.init(hangoverFrames: 3))
        XCTAssertEqual(steps(&gate, [0.1, 0.4, 0.9, 0.4, 0.1, 0.1, 0.8, 0.1, 0.1, 0.1, 0.1]),
                       [.idle, .idle, .open, .feed, .feed, .feed, .feed, .feed, .feed, .close, .idle])
        XCTAssertFalse(gate.isOpen)
    }

    func testGivesUpOnLongSpeechUntilItPauses() {
        var gate = WakeGate(.init(hangoverFrames: 2, capFrames: 3))
        XCTAssertEqual(steps(&gate, [0.9, 0.9, 0.9, 0.9, 0.1, 0.9, 0.1, 0.1, 0.9]),
                       [.open, .feed, .close, .skip, .skip, .skip, .skip, .skip, .open])
    }

    func testCooldownAfterADetection() {
        var gate = WakeGate(.init(cooldownFrames: 3))
        XCTAssertEqual(gate.step(0.9), .open)
        gate.detected()
        XCTAssertFalse(gate.isOpen)
        // Whatever he says in the next three frames cannot wake it again.
        XCTAssertEqual(steps(&gate, [0.9, 0.9, 0.9]), [.idle, .idle, .idle])
        XCTAssertEqual(gate.step(0.9), .open)
    }

    func testLooksComeAtTheStartOfAnUtteranceAndThenStop() {
        var looks = WakeLooks(.init(firstMs: 1_000, everyMs: 500, untilMs: 2_000, windowMs: 1_800))
        XCTAssertNil(looks.due(atMs: 5_000), "nobody is speaking")
        looks.begin(atMs: 10_000)
        let due = stride(from: 10_100, through: 16_000, by: 100).compactMap { looks.due(atMs: $0) }
        XCTAssertEqual(due, [10_000..<11_000, 10_000..<11_500, 10_200..<12_000, 10_700..<12_500])
        XCTAssertNil(looks.due(atMs: 16_100, last: true), "long over")
        looks.begin(atMs: 20_000)
        XCTAssertEqual(looks.due(atMs: 20_700, last: true), 20_000..<20_700, "a short utterance gets its look when it ends")
    }

    func testJudgesScoreAndPlace() {
        var looks = WakeLooks(.init(threshold: -0.5, startWithinMs: 1_000))
        looks.begin(atMs: 10_000)
        let wake = looks.judge(.init(score: -0.2, start: 5, end: 15), lookedFromMs: 10_000)
        XCTAssertEqual(wake, .init(score: -0.2, startMs: 10_400, endMs: 11_200))
        XCTAssertNil(looks.judge(.init(score: -0.6, start: 5, end: 15), lookedFromMs: 10_000))
        XCTAssertNil(looks.judge(.init(score: -0.2, start: 15, end: 25), lookedFromMs: 10_000), "too deep in the sentence")
        XCTAssertNil(looks.judge(nil, lookedFromMs: 10_000))
    }
}
