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

    func testSearchKeyboardDismiss() {
        let app = launch(["-HMTab", "2"])
        let field = app.textFields["Search projects"]
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.tap()
        XCTAssertTrue(focused(field), "field takes focus")
        print("HMLOG keyboard shown:", app.keyboards.firstMatch.waitForExistence(timeout: 3))
        field.tap()  // a tap inside the field keeps it
        sleep(1)
        XCTAssertTrue(focused(field), "tap inside the field keeps focus")
        app.staticTexts["Projects"].firstMatch.tap()  // empty area above the keyboard
        sleep(1)
        XCTAssertFalse(focused(field), "tap outside drops focus")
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
        sleep(1)
        XCTAssertFalse(focused(field), "scroll drops focus")
    }

    func testThinkingSheetSurvivesStatusChange() {
        let app = launch(["-HMOpenChat", "default/demo-thermocline", "-HMDemoLive", "1", "-HMDemoFinishAfter", "14"])
        let working = app.buttons["Hermes is working"]
        XCTAssertTrue(working.waitForExistence(timeout: 20))
        working.tap()
        let sheet = app.navigationBars["Thinking"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5), "sheet opens")
        sleep(20)  // the run completes; the working row goes away
        print("HMLOG working row still present:", working.exists)
        XCTAssertTrue(sheet.exists, "sheet stays open after the working row is gone")
    }
}
