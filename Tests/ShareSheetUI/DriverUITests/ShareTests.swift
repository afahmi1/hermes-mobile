import XCTest

@MainActor
final class ShareTests: XCTestCase {
    func testShareIntoDemoChat() throws {
        let driver = XCUIApplication()
        driver.launch()
        driver.buttons["Share fixture"].tap()

        let apps = [driver, XCUIApplication(bundleIdentifier: "com.apple.springboard")]
        func option(_ label: String) -> XCUIElement? {
            for app in apps {
                let matches = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label))
                if let hit = matches.allElementsBoundByIndex.first(where: { $0.isHittable }) { return hit }
            }
            return nil
        }
        func waitFor(_ label: String) -> XCUIElement? {
            let found = NSPredicate { _, _ in option(label) != nil }
            let ready = XCTNSPredicateExpectation(predicate: found, object: nil)
            guard XCTWaiter.wait(for: [ready], timeout: 8) == .completed else { return nil }
            return option(label)
        }
        if waitFor("Prometheus QA Share") == nil {
            try XCTUnwrap(waitFor("More")).tap()
        }
        guard let extensionCell = waitFor("Prometheus QA Share") else {
            XCTFail("Fixture extension missing from share sheet: " + driver.debugDescription)
            return
        }
        extensionCell.tap()
        let chat = driver.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Fixture conversation")).firstMatch
        guard chat.waitForExistence(timeout: 15) else { return XCTFail("Missing fixture conversation") }
        chat.tap()
        let openAfter = driver.switches["Open Prometheus after sending"]
        if openAfter.value as? String == "1" { openAfter.tap() }
        let field = driver.textFields["Add a message"].exists
            ? driver.textFields["Add a message"] : driver.textViews.firstMatch
        field.tap()
        field.typeText("Share sheet test message " + UUID().uuidString)
        let send = try XCTUnwrap(waitFor("Send"))
        XCTAssertTrue(send.isEnabled)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Demo chat selected"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        send.tap()
        XCTAssertTrue(driver.buttons["Share fixture"].waitForExistence(timeout: 10))
    }
}
