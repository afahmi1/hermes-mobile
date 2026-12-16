import XCTest

/// Rows keep their own state while the set of rows changes and after they scroll away and back: an expanded tool list
/// stays expanded, a loaded photo does not load again, and nothing on screen moves. Demo mode only.
/// `-HMDemoRowState` puts a tool list (`121t`) and a photo (`122`) above the live turn, `-HMDemoCueDir` sends this
/// test's events into the live stream, and `-HMRowCensus` counts row state births and photo loads.
/// `Tests/UI/row-state.sh <udid> [--rev <rev>]` runs these against this tree or another revision.
final class HMUIRowStateTests: XCTestCase {
    let bundle = "com.example.hermesmobile"
    let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("hmui-rows-\(UUID().uuidString)")
    let tools = "121t"
    let photo = "122"
    let digest = "probe-7-1200-900"
    private var cues = 0

    override func setUpWithError() throws {
        continueAfterFailure = true
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    private var censusPath: String { (dir as NSString).appendingPathComponent("census.json") }

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launchArguments = ["-HMDemo", "1", "-HMNoWhatsNew", "1", "-appTheme", "thermocline",
                               "-HMOpenChat", "default/demo-thermocline", "-HMDemoLive", "1", "-HMDemoRowState", "YES",
                               "-HMDemoCueDir", dir, "-HMRowCensus", censusPath,
                               "-HMScrollProbe", "rows", "-HMScrollProbeOut", dir] + extra
        app.launch()
        return app
    }

    // MARK: Driving the demo

    /// Sends events into the live stream (`-HMDemoCueDir`). The app polls for the next numbered file.
    private func cue(_ events: [[String: Any]]) {
        cues += 1
        let file = URL(fileURLWithPath: (dir as NSString).appendingPathComponent("\(cues).json"))
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: events).write(to: file, options: .atomic))
    }

    /// A change to the set of rows: a notice row arrives and the working row leaves, because its tool finished.
    private func changeRows(_ app: XCUIApplication) {
        let working = app.buttons["Hermes is working"]
        XCTAssertTrue(working.waitForExistence(timeout: 10), "the working row is there before the change")
        cue([["event": "notice", "text": "Row cue \(cues + 1)"], ["event": "tool.completed", "tool_name": "terminal"]])
        waitUntil("the working row left", timeout: 10) { !working.exists }
        Thread.sleep(forTimeInterval: 1.5)
        settle()
    }

    private func waitUntil(_ description: String, timeout: TimeInterval = 8, _ condition: @escaping () -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed, description)
    }

    private func census() -> (born: [String: Int], loads: [String: Int]) {
        guard let data = FileManager.default.contents(atPath: censusPath),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([:], [:]) }
        return ((j["born"] as? [String: Int]) ?? [:], (j["loads"] as? [String: Int]) ?? [:])
    }

    /// Where the list is, from the scroll probe: offset, end offset, at rest.
    private func probe() -> (o: Double, max: Double, rest: Bool)? {
        let path = (dir as NSString).appendingPathComponent("rows.state.json")
        guard let data = FileManager.default.contents(atPath: path),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let o = j["o"] as? Double, let max = j["max"] as? Double, let rest = j["rest"] as? Bool else { return nil }
        return (o, max, rest)
    }

    /// Waits until the list has rested in one place for a second.
    private func settle(timeout: TimeInterval = 30) {
        let end = Date().addingTimeInterval(timeout)
        var still: Date?
        var last: Double?
        while Date() < end {
            if let s = probe(), s.rest {
                if let l = last, abs(l - s.o) < 0.5 {
                    if still == nil { still = Date() }
                    if Date().timeIntervalSince(still!) >= 1.0 { return }
                } else { still = nil }
                last = s.o
            } else { still = nil }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTFail("the list never came to rest")
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ OR identifier == %@",
                                                             "timeline-" + id, "timeline-eager-" + id)).firstMatch
    }

    /// Every transcript row in the accessibility tree, by item ID, with its frame on screen. One snapshot.
    private func rows(_ app: XCUIApplication) -> [String: CGRect] {
        guard let root = try? app.snapshot() else { return [:] }
        var out: [String: CGRect] = [:]
        func walk(_ s: XCUIElementSnapshot) {
            for prefix in ["timeline-eager-", "timeline-"] where s.identifier.hasPrefix(prefix) {
                out[String(s.identifier.dropFirst(prefix.count))] = s.frame
                break
            }
            s.children.forEach(walk)
        }
        walk(root)
        return out
    }

    /// Rows on screen in both readings whose top moved by more than a point.
    private func moved(_ a: [String: CGRect], _ b: [String: CGRect]) -> [String] {
        a.keys.sorted().compactMap { id in
            guard let f = a[id], let g = b[id], abs(g.minY - f.minY) > 1 else { return nil }
            return "\(id) \(Int(f.minY))->\(Int(g.minY))"
        }
    }

    private func flick(_ app: XCUIApplication, from y0: CGFloat, to y1: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: y0))
            .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: y1)),
                   withVelocity: XCUIGestureVelocity(rawValue: 9000), thenHoldForDuration: 0)
    }

    /// Expands the tool list and returns its expanded height.
    private func expandTools(_ app: XCUIApplication) -> CGFloat {
        let row = element(app, tools)
        XCTAssertTrue(row.waitForExistence(timeout: 25), "the tool list is on screen")
        settle()
        let collapsed = row.frame.height
        let label = row.buttons.firstMatch
        if label.exists { label.tap() } else { row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap() }
        waitUntil("the tool list expanded") { row.frame.height > collapsed + 30 }
        settle()
        print("HMRowState tool list: \(collapsed) pt collapsed, \(row.frame.height) pt expanded")
        return row.frame.height
    }

    /// A slow drag down by a tenth of the screen: the list stops following the newest message and holds its place.
    private func read(_ app: XCUIApplication) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.25))
            .press(forDuration: 0.2, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.35)),
                   withVelocity: .slow, thenHoldForDuration: 0.4)
        settle()
    }

    /// Flicks more than four screens up into history, then back down to the newest message.
    private func scrollAwayAndBack(_ app: XCUIApplication) {
        let screen = Double(app.frame.height)
        for _ in 0..<16 {
            if let s = probe(), s.max - s.o > 5 * screen { break }
            flick(app, from: 0.18, to: 0.42)
        }
        settle()
        let away = probe().map { $0.max - $0.o } ?? 0
        print("HMRowState scrolled \(Int(away)) pt away (\(String(format: "%.1f", away / screen)) screens)")
        XCTAssertGreaterThan(away, 4 * screen, "scrolled several screens away")
        XCTAssertFalse(element(app, tools).exists, "the tool list left the screen")
        for _ in 0..<24 {
            if let s = probe(), s.max - s.o < 2 { break }
            flick(app, from: 0.42, to: 0.18)
        }
        settle()
    }

    private func askQuestions() {
        cue([["event": "clarify.request", "request_id": "rq1", "question": "Which build?", "choices": ["Debug", "Release"]],
             ["event": "clarify.request", "request_id": "rq2", "question": "Anything else?", "choices": [String]()]])
    }

    /// The second question's written answer: found by its placeholder while empty, by its text once typed.
    private func answerField(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "(elementType == %d OR elementType == %d) AND (placeholderValue == %@ OR label == %@ OR value CONTAINS %@)",
            XCUIElement.ElementType.textField.rawValue, XCUIElement.ElementType.textView.rawValue,
            "Your answer", "Your answer", "my own words")).firstMatch
    }

    /// Picks an option in the first question and types an answer in the second.
    private func answer(_ app: XCUIApplication) {
        let pick = app.buttons["Debug"]
        XCTAssertTrue(pick.waitForExistence(timeout: 10), "the question card arrived")
        pick.tap()
        let field = answerField(app)
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the second question takes a written answer")
        field.tap()
        field.typeText("my own words")
        XCTAssertTrue(app.buttons["Submit"].waitForExistence(timeout: 5), "both answers count before the change")
    }

    private func checkAnswers(_ app: XCUIApplication) {
        let field = answerField(app)
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the answer field is still there")
        let value = field.value as? String ?? ""
        XCTAssertTrue(value.contains("my own words"), "the typed answer survived (the field reads \"\(value)\")")
        XCTAssertTrue(app.buttons["Submit"].exists, "the picked option survived (Submit counts both answers)")
    }

    // MARK: a. Tool list across a change to the set of rows

    func testToolListStaysExpandedWhenRowsChange() {
        let app = launch()
        let expanded = expandTools(app)
        read(app)
        let before = rows(app)
        XCTAssertNotNil(before[tools], "the tool list is on screen before the change")
        changeRows(app)
        let after = rows(app)
        let height = after[tools]?.height ?? 0
        print("HMRowState a: tool list \(expanded) -> \(height) pt, moved: \(moved(before, after))")
        XCTAssertEqual(height, expanded, accuracy: 2, "the tool list is still expanded")
        XCTAssertEqual(moved(before, after), [], "no row on screen moved")
    }

    // MARK: b. Question card across a change to the set of rows

    func testQuestionAnswersSurviveRowChange() {
        let app = launch()
        XCTAssertTrue(app.buttons["Hermes is working"].waitForExistence(timeout: 25))
        settle()
        askQuestions()
        answer(app)
        changeRows(app)
        checkAnswers(app)
    }

    // MARK: c. Photo across a change to the set of rows

    func testPhotoDoesNotReloadWhenRowsChange() {
        let app = launch()
        XCTAssertTrue(element(app, photo).waitForExistence(timeout: 25), "the photo row is on screen")
        waitUntil("the photo started loading", timeout: 15) { (self.census().loads[self.digest] ?? 0) >= 1 }
        Thread.sleep(forTimeInterval: 2)
        settle()
        let before = census()
        changeRows(app)
        let after = census()
        print("HMRowState c: photo loads \(before.loads[digest] ?? 0) -> \(after.loads[digest] ?? 0), photo row built "
              + "\(before.born[photo] ?? 0) -> \(after.born[photo] ?? 0), tool row \(before.born[tools] ?? 0) -> \(after.born[tools] ?? 0)")
        XCTAssertEqual(after.loads[digest], before.loads[digest], "the photo did not load again")
        XCTAssertEqual(after.born[photo], before.born[photo], "the photo row kept its state")
        XCTAssertEqual(after.born[tools], before.born[tools], "the tool list row kept its state")
    }

    // MARK: d. The same after scrolling several screens away and back

    func testToolListStaysExpandedAfterScrollingAway() {
        let app = launch(["-HMDemoLong", "20"])
        let expanded = expandTools(app)
        let loads = census().loads[digest] ?? 0
        scrollAwayAndBack(app)
        let row = element(app, tools)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the tool list is back on screen")
        let first = rows(app)
        Thread.sleep(forTimeInterval: 1.5)
        let second = rows(app)
        let height = second[tools]?.height ?? 0
        print("HMRowState d-a: tool list \(expanded) -> \(height) pt, moved after arrival: \(moved(first, second)), "
              + "photo loads \(loads) -> \(census().loads[digest] ?? 0)")
        XCTAssertEqual(height, expanded, accuracy: 2, "the tool list came back expanded")
        XCTAssertEqual(moved(first, second), [], "no row moved after the list came back")
    }

    /// d again, with no host kept for touched rows (`-HMRowKeptLimit 0`, DEBUG): the tool list's host is let go far
    /// off screen, so it is built again on return and must start from what was opened, at the height it had.
    func testToolListStaysExpandedAfterItsHostIsReleased() {
        let app = launch(["-HMDemoLong", "20", "-HMRowKeptLimit", "0"])
        let expanded = expandTools(app)
        let built = census().born[tools] ?? 0
        scrollAwayAndBack(app)
        let row = element(app, tools)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the tool list is back on screen")
        let first = rows(app)
        Thread.sleep(forTimeInterval: 1.5)
        let second = rows(app)
        let height = second[tools]?.height ?? 0
        print("HMRowState d-released: tool list \(expanded) -> \(height) pt, built \(built) -> \(census().born[tools] ?? 0), "
              + "moved after arrival: \(moved(first, second))")
        XCTAssertEqual(height, expanded, accuracy: 2, "the rebuilt tool list came back expanded")
        XCTAssertEqual(moved(first, second), [], "no row moved after the list came back")
    }

    func testQuestionAnswersSurviveScrollingAway() {
        let app = launch(["-HMDemoLong", "20"])
        XCTAssertTrue(app.buttons["Hermes is working"].waitForExistence(timeout: 25))
        settle()
        askQuestions()
        answer(app)
        // Folding the card drops the field and its keyboard, so the transcript has room to scroll.
        let header = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@",
                                                      "INPUT NEEDED", "Fill in")).firstMatch
        XCTAssertTrue(header.exists, "the question card's header")
        header.tap()
        waitUntil("the card folded and the keyboard closed") { !app.keyboards.firstMatch.exists }
        scrollAwayAndBack(app)
        XCTAssertFalse(answerField(app).exists, "the card is still folded")
        header.tap()
        checkAnswers(app)
    }
}
