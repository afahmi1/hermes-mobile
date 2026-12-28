import XCTest

final class BotIdentityUITests: XCTestCase {
    private let coffee = "I take my coffee black."
    private let leaves = "I keep pressed leaves in a red scrapbook."
    private let changedByBot = "I started taking my coffee with oat milk."

    override func setUp() { continueAfterFailure = false }

    private func launch(_ extra: [String] = [], tab: String = "1") -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.example.hermesmobile")
        app.launchArguments = ["-HMDemo", "1", "-HMNoWhatsNew", "1", "-appTheme", "thermocline", "-HMTab", tab] + extra
        app.launch()
        return app
    }

    private func item(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func button(_ app: XCUIApplication, containing text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func tap(_ element: XCUIElement, in app: XCUIApplication, scroll: Bool = false,
                     file: StaticString = #filePath, line: UInt = #line) {
        if scroll {
            for _ in 0..<5 where !element.isHittable { app.swipeUp() }
        }
        XCTAssertTrue(element.waitForExistence(timeout: 10), "Missing \(element)", file: file, line: line)
        XCTAssertTrue(element.isHittable, "Not hittable: \(element)", file: file, line: line)
        element.tap()
    }

    private func openBot(_ app: XCUIApplication, _ bot: String = "Atlas") {
        let row = app.staticTexts[bot].firstMatch
        tap(row, in: app, scroll: true)
        XCTAssertTrue(app.navigationBars[bot].waitForExistence(timeout: 10))
    }

    private func openSection(_ app: XCUIApplication, _ key: String) {
        let card = item(app, "identity.card." + key)
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        tap(card, in: app, scroll: true)
    }

    private func input(_ app: XCUIApplication) -> XCUIElement {
        let field = app.textViews["identity.input"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        return field
    }

    private func findFact(_ text: String, in app: XCUIApplication) -> XCUIElement {
        let fact = button(app, containing: text)
        for _ in 0..<5 where !fact.isHittable { app.swipeUp() }
        XCTAssertTrue(fact.waitForExistence(timeout: 10))
        return fact
    }

    func testEditFactInTwoTapsAndSave() {
        let app = launch()
        openBot(app)
        // From the bot page: 1. card, 2. fact. Type without tapping the input.
        openSection(app, "user")
        tap(button(app, containing: coffee), in: app)
        let field = input(app)
        XCTAssertEqual(field.value as? String, coffee)
        XCTAssertTrue((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false)
        field.typeText(" Always.")
        XCTAssertEqual(field.value as? String, coffee + " Always.", "Caret starts at the end")
        tap(app.buttons["identity.save"], in: app)
        XCTAssertTrue(button(app, containing: coffee + " Always.").waitForExistence(timeout: 10))
        XCTAssertTrue(item(app, "identity.savedNote").exists)
    }

    func testAddThenSwipeDeleteAndUndo() {
        let app = launch()
        openBot(app)
        openSection(app, "memory")
        tap(app.buttons["identity.add"], in: app)
        let added = "The sketchbook is in the green bag."
        input(app).typeText(added)
        tap(app.buttons["identity.save"], in: app)
        let row = findFact(added, in: app)
        row.swipeLeft()
        let delete = app.buttons["Delete"]
        if delete.exists { delete.tap() }
        XCTAssertTrue(app.staticTexts["Fact deleted"].waitForExistence(timeout: 10))
        XCTAssertFalse(row.exists)
        tap(app.buttons["identity.undo"], in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
    }

    func testLongPersonalitySaveAndUndo() {
        let app = launch(["-HMDemoLongPersonality", "1"])
        openBot(app)
        openSection(app, "personality")
        tap(app.buttons["identity.personality.edit"], in: app)
        let field = input(app)
        let original = (field.value as? String) ?? ""
        XCTAssertEqual(original.count, 15_000)
        field.swipeDown()
        field.swipeUp()
        field.typeText(" Add a sketch.")
        XCTAssertTrue(((field.value as? String) ?? "").hasSuffix(" Add a sketch."))
        tap(app.buttons["identity.save"], in: app)
        let text = app.buttons["identity.personality.text"]
        XCTAssertTrue(text.waitForExistence(timeout: 10))
        XCTAssertTrue(text.label.hasSuffix(" Add a sketch."))
        tap(app.buttons["identity.undo"], in: app)
        XCTAssertEqual(text.label, original)
    }

    func testDiscardPromptKeepsDraftUntilConfirmed() {
        let app = launch()
        openBot(app)
        openSection(app, "memory")
        tap(app.buttons["identity.add"], in: app)
        let field = input(app)
        field.typeText("Not saved")
        let cancel = app.buttons["identity.cancel"]
        tap(cancel, in: app)
        let alert = app.alerts["Discard your changes?"]
        tap(alert.buttons["Keep Editing"], in: app)
        XCTAssertEqual(field.value as? String, "Not saved")
        tap(cancel, in: app)
        tap(alert.buttons["Discard"], in: app)
        XCTAssertFalse(button(app, containing: "Not saved").exists)
        XCTAssertTrue(app.navigationBars["Memory"].exists)
    }

    func testConflictKeepsMineAndAddsItWithoutReplacingTheirs() {
        let app = launch(["-HMDemoIdentityConflict", "1"])
        openBot(app)
        openSection(app, "user")
        tap(button(app, containing: coffee), in: app)
        input(app).typeText(" On weekdays.")
        tap(app.buttons["identity.save"], in: app)
        XCTAssertTrue(app.staticTexts["The bot changed this while you were editing."].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts[changedByBot].exists)
        XCTAssertTrue(app.staticTexts[coffee + " On weekdays."].exists)
        tap(app.buttons["identity.saveMine"], in: app)
        XCTAssertTrue(button(app, containing: changedByBot).waitForExistence(timeout: 10))
        _ = findFact(coffee + " On weekdays.", in: app)
    }

    func testTwoBotsKeepSeparateFactsAndHaveSearchOnlyWhenNeeded() {
        let app = launch()
        openBot(app)
        openSection(app, "user")
        XCTAssertTrue(button(app, containing: coffee).waitForExistence(timeout: 10))
        XCTAssertTrue(app.textFields["identity.search"].exists)
        XCTAssertFalse(button(app, containing: leaves).exists)
        app.navigationBars["About You"].buttons.firstMatch.tap()
        app.navigationBars["Atlas"].buttons.firstMatch.tap()
        openBot(app, "Research")
        openSection(app, "user")
        XCTAssertTrue(button(app, containing: leaves).waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["identity.search"].exists)
        XCTAssertFalse(button(app, containing: coffee).exists)
    }

    func testChatAvatarOpensBotWhileModelControlStillWorks() {
        let app = launch(["-HMOpenChat", "default/demo-thermocline"], tab: "0")
        let avatar = app.buttons["chat.botPage"]
        XCTAssertTrue(avatar.waitForExistence(timeout: 20))
        tap(avatar, in: app)
        XCTAssertTrue(app.navigationBars["Atlas"].waitForExistence(timeout: 10))
        XCTAssertTrue(item(app, "identity.card.user").waitForExistence(timeout: 10))
        app.navigationBars["Atlas"].buttons.firstMatch.tap()
        let runtime = app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Opus")).firstMatch
        tap(runtime, in: app)
        XCTAssertTrue(item(app, "contextSummary").waitForExistence(timeout: 10))
    }
}
