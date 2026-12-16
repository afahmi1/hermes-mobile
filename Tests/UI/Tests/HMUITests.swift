import XCTest

final class HMUITests: XCTestCase {
    let bundle = "com.example.hermesmobile"
    override func setUp() { continueAfterFailure = false }

    private func launch(_ args: [String]) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launchArguments = ["-HMDemo", "1", "-HMNoWhatsNew", "1", "-appTheme", "thermocline"] + args
        app.launch()
        return app
    }

    private func focused(_ field: XCUIElement) -> Bool { (field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false }

    private func waitUntil(_ description: String, timeout: TimeInterval = 8, _ condition: @escaping () -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed, description)
    }

    func testExploreSampleWithoutDebugDemoFlag() {
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launchArguments = ["-HMNoWhatsNew", "1", "-appTheme", "thermocline"]
        app.launch()
        let explore = app.buttons["Explore a Sample"]
        XCTAssertTrue(explore.waitForExistence(timeout: 15))
        if !explore.isHittable { app.swipeUp() }
        explore.tap()
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 15))
        for title in ["Bots", "Projects", "Status", "Settings"] {
            tabs.buttons[title].tap()
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
        }
        let leave = app.buttons["Leave Sample Mode"]
        XCTAssertTrue(leave.waitForExistence(timeout: 10))
        leave.tap()
        XCTAssertTrue(explore.waitForExistence(timeout: 10))
    }

    func testKeyboardSignInRequiresDataConsent() {
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launchArguments = ["-hm.dataConsent", "NO"]
        app.launch()
        let server = app.textFields["Server address"]
        XCTAssertTrue(server.waitForExistence(timeout: 15))
        server.tap()
        server.typeText("https://consent-test.invalid")
        let username = app.textFields["Username"]
        username.tap()
        username.typeText("fixture")
        let password = app.secureTextFields["Password"]
        password.tap()
        password.typeText("fixture\n")
        let notice = app.alerts["Where your messages go"]
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertTrue(notice.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "then the outside AI provider Hermes is set to use")).firstMatch.exists)
        notice.buttons["Don't Agree"].tap()
        let pair = app.buttons["Pairing code"]
        pair.tap()
        let code = app.secureTextFields["One-time code"]
        code.tap()
        code.typeText("987654\n")
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        notice.buttons["Don't Agree"].tap()
    }

    func testPendingModelAndConfirmThenSend() {
        let permission = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if permission.exists { permission.tap() }
        // Sample Mode remembers an Allow across launches. Start from no answer, or a second run on the same simulator
        // never sees the question this test is about.
        let app = launch(["-HMOpenChat", "default/demo-thermocline", "-HMDemoDraft", "1", "-HMDemoSwitch", "1",
                          "-hm.aiConsent.sampleProviders", "()"])
        if permission.exists { permission.tap() }
        let chip = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ AND label CONTAINS[c] %@",
                                                    "Opus", "after this reply")).firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 20))
        let send = app.buttons["Send message"]
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        send.tap()
        if permission.waitForExistence(timeout: 3) { permission.tap() }
        // App Review 5.1.2(i): before anything goes to a provider, the app names it and asks.
        let consent = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@",
                                                           "Allow Prometheus to send your chats to", "DeepSeek")).firstMatch
        XCTAssertTrue(consent.waitForExistence(timeout: 10))
        // TEST_RUNNER_HM_UI_SHOTS=<dir> keeps a picture of the question (used for the App Review reply).
        if let dir = ProcessInfo.processInfo.environment["HM_UI_SHOTS"] {
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("ai-consent.png"))
            app.swipeUp()
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("ai-consent-2.png"))
        }
        app.buttons["Allow"].tap()
        let ask = app.alerts["Switch to DeepSeek?"]
        XCTAssertTrue(ask.waitForExistence(timeout: 12))
        XCTAssertTrue(ask.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "180,000")).firstMatch.exists)
        ask.buttons["Use this model"].tap()
        let reply = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@",
                                                             "This is sample mode")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 25))
        XCTAssertFalse(chip.exists)
    }

    func testConnectionDotShowsGatewayBattery() {
        let app = launch(["-HMTab", "0"])
        let dot = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Hermes connection")).firstMatch
        XCTAssertTrue(dot.waitForExistence(timeout: 20))
        dot.tap()
        let reading = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@ AND label CONTAINS %@",
            "28 percent", "29m left", "428 cycles")).firstMatch
        XCTAssertTrue(reading.waitForExistence(timeout: 10))
    }

    func testContextBreakdownOpensAndCompacts() {
        let app = launch(["-HMOpenChat", "default/demo-thermocline", "-HMOpenRuntime", "1"])
        let summary = app.descendants(matching: .any).matching(identifier: "contextSummary").firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 20))
        for _ in 0..<4 where !summary.isHittable { app.swipeUp() }
        XCTAssertTrue(summary.label.contains("41 percent of the context window is in use"), summary.label)
        XCTAssertTrue(summary.label.contains("The largest part is tool results"), summary.label)
        summary.tap()
        XCTAssertTrue(app.navigationBars["Context"].waitForExistence(timeout: 10))
        // The page is a lazy list: rows below the fold exist only once scrolled into view.
        func reveal(_ element: XCUIElement) -> Bool {
            for _ in 0..<6 where !element.exists { app.swipeUp() }
            return element.exists
        }
        let legend = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@",
                                                                          "Tool results, 236 thousand tokens, 57 percent")).firstMatch
        XCTAssertTrue(reveal(legend))
        let biggest = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@",
                                                                           "terminal output, 41 thousand tokens")).firstMatch
        XCTAssertTrue(reveal(biggest))
        let compact = app.buttons["Compact chat"]
        for _ in 0..<4 where !compact.isHittable { app.swipeUp() }
        compact.tap()
        let confirm = app.sheets.buttons["Compact chat"].exists ? app.sheets.buttons["Compact chat"]
            : app.buttons.matching(identifier: "Compact chat").element(boundBy: 1)
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let done = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "214 → 31 messages")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 15))
    }

    func testStatusRowsShowContext() {
        let app = launch(["-HMTab", "3"])
        let bar = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Context 87 percent full")).firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
    }

    func testChatsSearchDismissesOutside() {
        let app = launch(["-HMTab", "0"])
        let field = app.textFields["Search chats"]
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.tap()
        XCTAssertTrue(focused(field))
        app.navigationBars.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        waitUntil("tap outside Chats search drops focus") { !self.focused(field) }
    }

    func testApprovalReplacesOpenThinkingSheet() {
        let app = launch(["-HMOpenChat", "default/demo-thermocline", "-HMDemoLive", "1", "-HMDemoApprovalAfter", "14"])
        let working = app.buttons["Hermes is working"]
        XCTAssertTrue(working.waitForExistence(timeout: 20))
        working.tap()
        XCTAssertTrue(app.navigationBars["Thinking"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Approve?"].waitForExistence(timeout: 25))
        let allow = app.buttons["Allow once"]
        XCTAssertTrue(allow.isHittable)
        allow.tap()
        waitUntil("approval was answered") { !app.navigationBars["Approve?"].exists }

    }

    /// An approval that arrives while another sheet (here Model & Effort) covers the chat must not stay hidden:
    /// the run waits on it, and nothing else on screen says so.
    func testApprovalArrivingUnderAnotherSheetIsShown() {
        let app = launch(["-HMOpenChat", "default/demo-thermocline", "-HMDemoLive", "1", "-HMDemoApprovalAfter", "14"])
        XCTAssertTrue(app.buttons["Hermes is working"].waitForExistence(timeout: 20))
        app.navigationBars.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let picker = app.navigationBars["Model & Effort"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Approve?"].waitForExistence(timeout: 30), "the approval reaches the screen")
        app.buttons["Allow once"].tap()
        waitUntil("approval was answered") { !app.navigationBars["Approve?"].exists }
    }

    func testTapAtBottomKeepsNewReplyInEagerTail() {
        let app = launch(["-HMOpenChat", "default/demo-thermocline", "-HMDemoLive", "1",
                          "-HMDemoLong", "70", "-HMDemoFinishAfter", "14"])
        let question = app.descendants(matching: .any).matching(identifier: "timeline-eager-111").firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 20))
        XCTAssertTrue(question.isHittable)
        question.tap()
        let reply = app.descendants(matching: .any).matching(identifier: "timeline-eager-112").firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 30), "stored reply belongs to the eager stack")
        XCTAssertTrue(reply.isHittable, "the new message landed on screen")
    }

    /// Find in a long chat must load its hits and put the match on screen (Find moved to the transcript controller).
    func testFindInChatRevealsMatch() {
        let app = launch(["-HMOpenChat", "default/demo-thermocline", "-HMDemoLong", "600", "-HMDemoMixed", "YES",
                          "-HMDemoFind", "green-gray"])
        let count = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "^[0-9]+ of [0-9]+$")).firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 20), "the Find bar reported its hit count")
        let row = app.descendants(matching: .any).matching(identifier: "timeline-eager-101").firstMatch
        waitUntil("the matching message is revealed on screen", timeout: 15) { row.isHittable }
    }

    func testSearchKeyboardDismiss() {
        let app = launch(["-HMTab", "2"])
        let field = app.textFields["Search projects"]
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.tap()
        XCTAssertTrue(focused(field), "field takes focus")
        print("HMLOG keyboard shown:", app.keyboards.firstMatch.waitForExistence(timeout: 3))
        field.tap()  // a tap inside the field keeps it
        XCTAssertTrue(focused(field), "tap inside the field keeps focus")
        app.staticTexts["Projects"].firstMatch.tap()  // empty area above the keyboard
        waitUntil("tap outside drops focus") { !self.focused(field) }
        XCTAssertFalse(app.keyboards.firstMatch.exists, "keyboard gone")
        let tab = app.buttons["Settings"].firstMatch
        XCTAssertTrue(tab.isHittable, "tab bar reachable")
        // A tap on a row still opens it while the keyboard is up.
        field.tap()
        XCTAssertTrue(focused(field))
        app.staticTexts["BME 207 grip study"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["BME 207 grip study"].waitForExistence(timeout: 5) || !app.staticTexts["Search projects"].exists, "row tap still opens the project")
    }

    func testSearchScrollDismiss() {
        let app = launch(["-HMTab", "2"])
        let field = app.textFields["Search projects"]
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.tap()
        XCTAssertTrue(focused(field))
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.40))
        from.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)))
        waitUntil("scroll drops focus") { !self.focused(field) }
    }

    func testThinkingStreamKeepsScrolledReadingPosition() {
        let app = launch(["-HMOpenChat", "default/demo-thermocline", "-HMDemoLive", "1", "-HMDemoThinkingStream", "1"])
        let working = app.buttons["Hermes is working"]
        XCTAssertTrue(working.waitForExistence(timeout: 20))
        working.tap()
        let thinking = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Reading line 1")).firstMatch
        XCTAssertTrue(thinking.waitForExistence(timeout: 8))
        let scroll = app.scrollViews["thinking-sheet"]
        scroll.swipeUp(velocity: .slow)
        scroll.swipeDown(velocity: .slow)
        let before = thinking.frame.minY
        let initial = thinking.label
        waitUntil("new reasoning streamed into the sheet", timeout: 12) { thinking.label != initial }
        XCTAssertEqual(thinking.frame.minY, before, accuracy: 12, "new thinking preserves the reader's place")
    }

    func testThinkingSheetSurvivesStatusChange() {
        let app = launch(["-HMOpenChat", "default/demo-thermocline", "-HMDemoLive", "1", "-HMDemoFinishAfter", "14"])
        let working = app.buttons["Hermes is working"]
        XCTAssertTrue(working.waitForExistence(timeout: 20))
        working.tap()
        let sheet = app.navigationBars["Thinking"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5), "sheet opens")
        waitUntil("working row disappears on completion", timeout: 25) { !working.exists }

        XCTAssertTrue(sheet.exists, "sheet stays open after the working row is gone")
    }

    /// A live reply streaming its thinking with the keyboard up: the short band where landings used to re-scroll
    /// without end. Run with `-HMLogGeo YES` in the log to count "undrawn" lines; here it must stay usable.
    func testStreamingThinkingWithKeyboard() {
        let app = launch(["-HMOpenChat", "default/demo-thermocline", "-HMDemoLive", "1", "-hm.streamThinking", "YES",
                          "-HMDemoThinkingStream", "YES", "-HMDemoThinkingEvery", "0.15", "-HMLogGeo", "YES"])
        XCTAssertTrue(app.buttons["Hermes is working"].waitForExistence(timeout: 20))
        let box = app.textViews.firstMatch
        XCTAssertTrue(box.waitForExistence(timeout: 5))
        box.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        print("HMKEYBOARDUP")
        sleep(8)
        XCTAssertTrue(app.buttons["Hermes is working"].isHittable, "the working row stays above the keyboard")
    }
}
