import XCTest

/// Reply audio and video in the chat.
///
/// The demo tests run in the normal suite: `-HMDemoMedia YES` adds a reply with a short clip and one with a damaged
/// copy, both files on the phone. `testScratchBridgeRepliesPlay` runs only through `Tests/media_sim_probe.py`, which
/// starts a scratch bridge with a fake gateway, writes a chat whose replies hand over files with MEDIA: lines, and
/// passes the sign-in as TEST_RUNNER_HM_MEDIA_* variables (not demo mode). Run any other way, it skips.
/// Its screenshots: the test writes `<shots>/<step>.ready` and waits for the probe to answer with
/// `xcrun simctl io <udid> screenshot <shots>/<step>.png`. Without an answer it saves its own XCUIScreen capture.
final class HMUIMediaTests: XCTestCase {
    let bundle = "com.example.hermesmobile"
    private var shots: URL!
    private var notes: [[String: String]] = []

    override func setUp() { continueAfterFailure = true }

    private func demo() -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launchArguments = ["-HMDemo", "1", "-HMNoWhatsNew", "1", "-appTheme", "thermocline",
                               "-HMOpenChat", "default/demo-thermocline", "-HMDemoMedia", "YES"]
        app.launch()
        return app
    }

    private func waitUntil(_ description: String, timeout: TimeInterval = 8, _ condition: @escaping () -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed, description)
    }

    private func value(_ element: XCUIElement) -> String { (element.value as? String) ?? "" }

    /// "Playing, 3 seconds of 6 seconds" -> 3.
    private func elapsed(_ element: XCUIElement) -> Int? {
        let text = value(element)
        guard let comma = text.firstIndex(of: ",") else { return nil }
        return text[text.index(after: comma)...].split(separator: " ").first.flatMap { Int($0) }
    }

    func testDemoAudioRowPlaysAndTimeAdvances() {
        let app = demo()
        let row = app.buttons["Audio release-note.wav"]
        XCTAssertTrue(row.waitForExistence(timeout: 20), "the sample audio row")
        waitUntil("the length shows before the first play") { self.value(row).hasSuffix("of 6 seconds") }
        XCTAssertTrue(app.buttons["Open release-note.wav in Quick Look"].exists, "Quick Look sits beside a working clip")
        row.tap()
        waitUntil("it plays") { self.value(row).hasPrefix("Playing") }
        let first = elapsed(row) ?? 0
        waitUntil("the time advances while it plays", timeout: 6) { (self.elapsed(row) ?? 0) >= first + 2 }
        if let dir = ProcessInfo.processInfo.environment["HM_UI_SHOTS"] {
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("playing-row.png"))
        }
        row.tap()
        waitUntil("a second tap pauses") { self.value(row).hasPrefix("Paused") }
        let held = elapsed(row)
        sleep(2)
        XCTAssertEqual(elapsed(row), held, "paused, the time holds: \(value(row))")
    }

    func testDemoDamagedClipShowsReasonAndQuickLook() {
        let app = demo()
        let row = app.buttons["Audio damaged-copy.m4a"]
        XCTAssertTrue(row.waitForExistence(timeout: 20), "the damaged clip's row")
        row.tap()
        waitUntil("the system's reason replaces the state", timeout: 10) { self.value(row).hasPrefix("Couldn't play: ") }
        let line = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Couldn't play: ")).firstMatch
        XCTAssertTrue(line.exists, "the failure line is on screen")
        XCTAssertTrue(app.buttons["Retry damaged-copy.m4a"].exists, "retry stays one tap away")
        let fallback = app.buttons["Open damaged-copy.m4a in Quick Look"]
        XCTAssertTrue(fallback.exists, "Quick Look is offered in its place")
        if let dir = ProcessInfo.processInfo.environment["HM_UI_SHOTS"] {
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("failed-row.png"))
        }
        fallback.tap()
        // TEST_RUNNER_HM_UI_SHOTS=<dir> keeps a picture and the element tree of what the fallback opened.
        if let dir = ProcessInfo.processInfo.environment["HM_UI_SHOTS"] {
            sleep(3)
            let base = URL(fileURLWithPath: dir)
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: base.appendingPathComponent("quick-look.png"))
            try? app.debugDescription.write(to: base.appendingPathComponent("quick-look.txt"), atomically: true, encoding: .utf8)
        }
        // Quick Look's own view and close button, by their identifiers (the button's label is a lowercase "close").
        let quickLook = app.otherElements["QLPreviewControllerView"]
        XCTAssertTrue(quickLook.waitForExistence(timeout: 10), "Quick Look opened the file")
        app.buttons["QLOverlayDoneButtonAccessibilityIdentifier"].tap()
        XCTAssertTrue(quickLook.waitForNonExistence(timeout: 5), "and closes back to the chat")
        XCTAssertTrue(row.exists, "the row is still there")
    }

    func testDemoDamagedVideoShowsReasonOverTheTile() {
        let app = demo()
        let tile = app.buttons["Video damaged-recording.mp4"]
        XCTAssertTrue(tile.waitForExistence(timeout: 20), "the damaged video's tile")
        for _ in 0..<4 where !tile.isHittable { app.swipeDown(velocity: .slow); sleep(1) }
        tile.tap()
        waitUntil("the system's reason replaces the state", timeout: 10) { self.value(tile).hasPrefix("Couldn't play: ") }
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Couldn't play: ")).firstMatch.exists,
                      "the failure line sits over the tile")
        XCTAssertTrue(app.buttons["Open damaged-recording.mp4 in Quick Look"].exists, "with Quick Look in its place")
        XCTAssertTrue(app.buttons["Retry damaged-recording.mp4"].exists)
        if let dir = ProcessInfo.processInfo.environment["HM_UI_SHOTS"] {
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("failed-video.png"))
        }
    }

    func testScratchBridgeRepliesPlay() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["HM_MEDIA_SERVER"], let token = env["HM_MEDIA_TOKEN"], let chat = env["HM_MEDIA_CHAT"],
              let dir = env["HM_MEDIA_SHOTS"], let names = env["HM_MEDIA_NAMES"]
        else { throw XCTSkip("Needs a scratch bridge: run Tests/media_sim_probe.py") }
        shots = URL(fileURLWithPath: dir)
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launchEnvironment = ["HMServer": server, "HMToken": token]
        app.launchArguments = ["-HMNoWhatsNew", "1", "-HMOpenChat", "default/" + chat, "-appTheme", "thermocline",
                               "-hm.dataConsent", "YES", "-hm.aiConsent.providers", "(\"?\")"]
        app.launch()
        // Newest first: the chat opens at the bottom, so later files are on screen before earlier ones.
        let files = names.split(separator: ",").map(String.init).reversed()
        let first = player(app, files.first ?? "")
        XCTAssertTrue(first.waitForExistence(timeout: 30), "the newest reply file never showed")
        sleep(3)  // posters and lengths load
        shot("1-chat", app)
        for (n, name) in files.enumerated() {
            let row = player(app, name)
            reveal(row, app)
            note(name, "before", row)
            let slug = name.replacingOccurrences(of: ".", with: "-")
            shot("\(n + 2)a-\(slug)-before", app)
            if row.isHittable { row.tap() } else { row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
            sleep(5)
            note(name, "after", row)
            shot("\(n + 2)b-\(slug)-after", app)
        }
        let data = try JSONSerialization.data(withJSONObject: notes, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: shots.appendingPathComponent("ui-notes.json"))
    }

    /// The play control for a file: "Audio <name>" or "Video <name>".
    private func player(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "(label BEGINSWITH 'Audio ' OR label BEGINSWITH 'Video ') AND label ENDSWITH %@", name)).firstMatch
    }

    /// Scroll toward older messages until the row is on screen.
    private func reveal(_ row: XCUIElement, _ app: XCUIApplication) {
        for _ in 0..<6 where !(row.exists && row.isHittable) {
            app.swipeDown(velocity: .slow)
            sleep(1)
        }
    }

    private func note(_ name: String, _ when: String, _ row: XCUIElement) {
        notes.append(["file": name, "when": when, "exists": "\(row.exists)", "label": row.exists ? row.label : "",
                      "value": row.exists ? value(row) : "", "frame": row.exists ? "\(row.frame)" : ""])
    }

    private func shot(_ step: String, _ app: XCUIApplication) {
        let ready = shots.appendingPathComponent(step + ".ready")
        let png = shots.appendingPathComponent(step + ".png")
        FileManager.default.createFile(atPath: ready.path, contents: Data())
        for _ in 0..<40 where !FileManager.default.fileExists(atPath: png.path) { usleep(250_000) }
        if !FileManager.default.fileExists(atPath: png.path) {
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: shots.appendingPathComponent(step + "-xcui.png"))
        }
    }
}
