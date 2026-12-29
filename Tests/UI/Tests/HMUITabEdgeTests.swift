import XCTest

/// The canvas fades over the last rows above the tab bar (`HMTabEdge`). These hold the two things that went wrong while
/// it was built: Select mode rebuilt the inbox, and a fade that asks who is on screen can land on a chat's composer.
final class HMUITabEdgeTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func launch(_ args: [String]) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.example.hermesmobile")
        app.launchArguments = ["-HMDemo", "1", "-HMNoWhatsNew", "1", "-appTheme", "thermocline"] + args
        app.launch()
        return app
    }

    private func keep(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name; shot.lifetime = .keepAlways
        add(shot)
    }

    /// Entering and leaving Select mode keeps the reader's place in the inbox.
    func testSelectModeKeepsPlace() {
        let app = launch(["-HMTab", "0"])
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Thermocline polish'")).firstMatch.waitForExistence(timeout: 20))
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        for _ in 0..<2 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)).press(forDuration: 0.05, thenDragTo: top, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        let rows = app.buttons.matching(NSPredicate(format: "label CONTAINS ' AM' OR label CONTAINS ' PM' OR label CONTAINS 'Dec '"))
        let marker = (0..<rows.count).map { rows.element(boundBy: $0) }.first { $0.frame.midY > 300 && $0.frame.midY < 560 }
        guard let marker else { return XCTFail("a chat in the middle of the screen") }
        let words = String(marker.label.prefix(16)), before = marker.frame.midY
        let same = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", words)).firstMatch
        keep("scrolled")
        app.buttons["More"].firstMatch.tap()
        app.buttons["Select chats"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Select all loaded chats"].waitForExistence(timeout: 5))
        XCTAssertTrue(same.waitForExistence(timeout: 5), "the same chat is still loaded in Select mode")
        XCTAssertEqual(same.frame.midY, before, accuracy: 90, "Select mode kept the place")
        keep("selecting")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.buttons["More"].waitForExistence(timeout: 5))
        XCTAssertEqual(same.frame.midY, before, accuracy: 90, "leaving Select mode kept the place")
    }

    /// A chat opened from the inbox, and the inbox after it closes.
    func testChatComposerStaysClear() {
        let app = launch(["-HMTab", "0"])
        let chat = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Thermocline polish'")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 20))
        chat.tap()
        let send = app.buttons["Send message"]
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        keep("chat")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(chat.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Status"].firstMatch.isHittable, "the fade does not take taps meant for the tab bar")
        app.buttons["Bots"].firstMatch.tap()
        let bot = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Research'")).firstMatch
        XCTAssertTrue(bot.waitForExistence(timeout: 10))
        bot.tap()
        XCTAssertTrue(app.navigationBars["Research"].waitForExistence(timeout: 5))
        sleep(1)
        keep("bot page")
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["identity.bot.barTitle"].waitForExistence(timeout: 5), "the bar names the bot once its header is gone")
        keep("bot page scrolled")
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Grip strength'")).firstMatch.tap()
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        sleep(1)
        keep("chat from bot")
    }
}
