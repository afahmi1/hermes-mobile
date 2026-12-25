import XCTest

/// Settings > Voice > Wake phrase (docs/voice/app.md, "Wake phrase settings"), in demo mode. `-HMStandbyDemo <scene>` puts a
/// pretend phone, Mac and microphone around the real section, center and teacher; without it the demo's bridge does not
/// list `standby_v1`. HM_SHOTS=<folder> (as TEST_RUNNER_HM_SHOTS for xcodebuild) also saves every scene, light and dark.
final class HMUIWakePhraseTests: XCTestCase {
    private var app: XCUIApplication!
    override func setUp() { continueAfterFailure = false }
    override func tearDown() { XCUIDevice.shared.appearance = .light }

    private func launch(_ scene: String?, scroll: String = "wakeTeach", _ extra: [String] = []) {
        app = XCUIApplication(bundleIdentifier: "com.example.hermesmobile")
        app.launchArguments = ["-HMDemo", "1", "-HMNoWhatsNew", "1", "-HMTab", "4", "-appTheme", "thermocline"] + extra
        if let scene { app.launchArguments += ["-HMStandbyDemo", scene, "-HMSettingsScroll", scroll] }
        app.launch()
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    private func wait(_ what: String, _ timeout: TimeInterval = 15, _ done: @escaping () -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in done() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed, "\(what)\n\(app.debugDescription)")
    }

    private func waitFor(_ id: String, _ text: String, _ timeout: TimeInterval = 15) {
        wait("\(id) says “\(text)”", timeout) { self.element(id).exists && self.element(id).label.contains(text) }
    }

    /// Scrolls the form until the control is between the bars.
    private func show(_ id: String) -> XCUIElement {
        let control = element(id)
        let page = app.frame.insetBy(dx: 0, dy: 150)
        for _ in 0..<14 {
            let y = control.exists ? control.frame.midY : nil
            if let y, page.minY...page.maxY ~= y { return control }
            let up = y.map { $0 < page.minY } ?? false
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.45 : 0.65))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.65 : 0.45)), withVelocity: .slow, thenHoldForDuration: 0.05)
        }
        XCTFail("\(id) does not come into view\n\(app.debugDescription)")
        return control
    }

    /// SwiftUI makes the whole row the switch; its knob is at the right end. A busy Mac can lose a synthesized touch (once in
    /// nine runs, and the recording shows not even a pressed switch), so one that changed nothing is sent once more. A switch
    /// that does not work fails all the same.
    private func flip(_ id: String) {
        let control = show(id), before = control.value as? String
        for _ in 0..<2 {
            control.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            let end = Date().addingTimeInterval(6)
            while Date() < end { if element(id).value as? String != before { return }; usleep(100_000) }
        }
        XCTFail("\(id) stays \(before ?? "nil")")
    }

    private func openTeaching() {
        show("wake.teach").tap()
        XCTAssertTrue(element("teach.button").waitForExistence(timeout: 5))
    }

    func testHiddenWithoutTheFeature() {
        launch(nil)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 20))
        _ = show("settings.voiceHeadsetMicrophone")
        // The form makes its rows as they come into view, so look on every page down to its end.
        for _ in 0..<12 {
            for id in ["wake.switch", "wake.phrase", "wake.teach", "wake.chat", "wake.sound", "wake.modelAction"] { XCTAssertFalse(element(id).exists, id) }
            if app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'App version'")).firstMatch.isHittable { return }
            app.swipeUp(velocity: 700)
        }
        XCTFail("never reached the end of Settings\n\(app.debugDescription)")
    }

    /// Everything is missing: one item at a time, each with one button, and it listens after the last one.
    func testTheSwitchWalksThroughWhatIsMissing() {
        launch("off", scroll: "wakePhrase")
        XCTAssertTrue(element("wake.switch").waitForExistence(timeout: 20))
        XCTAssertFalse(element("wake.step").exists || element("wake.line").exists, "off asks for nothing")
        flip("wake.switch")
        let walk = [("Sign in", "Sign In"), ("needs the microphone", "Allow Microphone"), ("speech model isn’t", "Download"),
                    ("listening model isn’t", "Download"), ("AI provider", "Review"), ("isn’t answering", "Try Again")]
        for (text, action) in walk {
            waitFor("wake.step", text)
            XCTAssertFalse(element("wake.line").exists, "it does not listen yet")
            waitFor("wake.stepAction", action)
            element("wake.stepAction").tap()
            if action == "Download" {
                let download = app.buttons.matching(NSPredicate(format: "label == 'Download' AND identifier != 'wake.stepAction'")).firstMatch
                XCTAssertTrue(download.waitForExistence(timeout: 5), "one question first")
                if text.hasPrefix("listening") { XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '104 MB to download, about 550 MB'")).firstMatch.exists) }
                download.tap()
            }
        }
        waitFor("wake.line", "Listening for “Hey Prometheus”.")
        flip("wake.switch")
        wait("off again") { !self.element("wake.line").exists && !self.element("wake.step").exists }
    }

    func testTeachingRows() {
        launch("teaching")
        waitFor("wake.teach", "2 of 5", 20)
        openTeaching()
        XCTAssertTrue(element("teach.row.1").label.contains("hey promethius") && element("teach.row.2").label.contains("hey promesus"))
        waitFor("teach.button", "Continue")
        element("teach.button").tap()
        // The pretend microphone: the first take repeats one it knows, the second is not clear, then two more.
        for (row, text) in [("teach.row.3", "Same as before."), ("teach.row.4", "Not clear enough to use."), ("teach.row.4", "Just as you typed it."), ("teach.row.5", "It listens for this too.")] {
            waitFor("teach.button", "Tap, Then Say It")
            element("teach.button").tap()
            waitFor(row, text)
        }
        waitFor("teach.button", "Teach Again")
        waitFor("teach.note", "That’s all five. Say it now to try it.")
        app.navigationBars.buttons.firstMatch.tap()
        waitFor("wake.teach", "5 of 5")
        waitFor("wake.line", "Listening for")
    }

    func testDeleteASpelling() {
        launch("listening")
        waitFor("wake.teach", "It also listens for 3 ways you say it.", 20)
        openTeaching()
        for (row, spelling) in [(1, "hey promethius"), (2, "hey promesus"), (4, "they prometheus")] {
            XCTAssertTrue(element("teach.row.\(row)").label.contains("“\(spelling)”"), spelling)
            XCTAssertEqual(app.buttons["teach.delete.\(row)"].label, "Delete “\(spelling)”")
        }
        XCTAssertFalse(app.buttons["teach.delete.3"].exists, "nothing was learned from the one he typed")
        app.buttons["teach.delete.1"].tap()
        wait("both takes of it are gone") { self.element("teach.row.1").label.contains("hey promesus") && self.element("teach.row.4").label.contains("Take 4") }
        app.navigationBars.buttons.firstMatch.tap()
        waitFor("wake.teach", "3 of 5, It also listens for 2 ways you say it.")
    }

    func testAnotherPhraseIsCheckedAndAsksFirst() {
        launch("listening")
        let field = app.textFields["wake.phrase"]
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        func type(_ text: String) {
            show("wake.phrase").coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 30) + text + "\n")
        }
        type("Hey Al")
        waitFor("wake.phraseProblem", "Too short: 5 letters.")
        type("Hey Hermes")
        let change = app.buttons["Change Phrase"]
        XCTAssertTrue(change.waitForExistence(timeout: 5), "what it learned would be lost, so he is asked")
        change.tap()
        waitFor("wake.line", "Listening for “Hey Hermes”.")
        waitFor("wake.teach", "Not yet")
        XCTAssertFalse(element("wake.phraseProblem").exists)
    }

    func testPickAChatAndDeleteTheModel() {
        launch("listening")
        waitFor("wake.chat", "A new chat", 20)
        show("wake.chat").tap()
        let recent = element("wakeChat.recent")
        XCTAssertTrue(recent.waitForExistence(timeout: 10), "his recent chats")
        let title = recent.label.components(separatedBy: ",")[0]
        recent.tap()
        waitFor("wake.chat", title)
        show("wake.delete").tap()
        let delete = app.buttons.matching(NSPredicate(format: "label == 'Delete Listening Model' AND identifier != 'wake.delete'")).firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        waitFor("wake.modelAction", "Download")
        XCTAssertEqual(show("wake.switch").value as? String, "0", "without the model it is off")
    }

    /// Nothing pretended but the Mac and the voice. `Tests/UI/wake_lesson.py` puts the real models in place, says the phrase every
    /// 3 s in place of the microphone and checks afterwards what reached the Mac. Two takes while it is off, then three while it
    /// listens, and the phrase wakes it as soon as the lesson is over.
    func testALessonWithTheRealModel() throws {
        let given = ProcessInfo.processInfo.environment
        guard let mac = given["HM_LESSON_MAC"], let voice = given["HM_LESSON_VOICE"] else { throw XCTSkip("Tests/UI/wake_lesson.py runs this one") }
        app = XCUIApplication(bundleIdentifier: "com.example.hermesmobile")
        app.launchArguments = ["-HMServer", mac, "-HMToken", "sim-token", "-HMNoWhatsNew", "1", "-HMTab", "4", "-appTheme", "thermocline", "-HMSettingsScroll", "wakeTeach"]
        app.launchEnvironment = ["HMStandbyWav": voice]
        app.launch()
        waitFor("wake.teach", "Not yet", 60)
        openTeaching()
        teach(until: 2)
        app.navigationBars.buttons.firstMatch.tap()
        waitFor("wake.teach", "2 of 5")
        XCTAssertFalse(element("wake.line").exists, "it was off, and it is off again")
        flip("wake.switch")
        waitFor("wake.step", "AI provider", 60)
        element("wake.stepAction").tap()
        XCTAssertTrue(app.buttons["Allow"].waitForExistence(timeout: 10))
        app.buttons["Allow"].tap()
        waitFor("wake.line", "Listening for", 60)
        openTeaching()
        teach(until: 5)
        waitFor("teach.note", "That’s all five.")
        app.navigationBars.buttons.firstMatch.tap()
        waitFor("wake.line", "In a conversation", 30)
        // The pretend Mac has no voice service, so this conversation ends by itself. Then it listens again.
        waitFor("wake.line", "Listening for", 90)
    }

    /// Goes on with the lesson until that many takes were good. A silent take, or one it cannot spell, is said again.
    private func teach(until goal: Int) {
        element("teach.button").tap()
        for _ in 0..<20 {
            usleep(500_000)
            wait("ready for a take, or done", 60) {
                let button = self.element("teach.button")
                return button.exists && ["Tap, Then Say It", "Teach Again"].contains(button.label)
            }
            let good = (1...5).filter { element("teach.row.\($0)").label.contains("“") }.count
            if good >= goal { return }
            print("LESSON take \(good + 1) at \(Date().timeIntervalSince1970)")
            element("teach.button").tap()
        }
        XCTFail("20 takes and not \(goal) good ones\n\(app.debugDescription)")
    }

    /// Every scene and the screens behind it, light and dark, as PNG. For looking at, so it runs only with HM_SHOTS.
    func testShots() throws {
        guard let folder = ProcessInfo.processInfo.environment["HM_SHOTS"] else { throw XCTSkip("HM_SHOTS is not set") }
        let scenes = [("off", "wake.teach", "Not yet"), ("signin", "wake.step", "Sign in"), ("microphone", "wake.stepAction", "Allow"), ("denied", "wake.stepAction", "Open Settings"),
                      ("speech", "wake.step", "speech model"), ("model", "wake.step", "listening model"), ("consent", "wake.step", "AI provider"), ("mac", "wake.step", "answering"),
                      ("downloading", "wake.step", "40%"), ("retry", "wake.step", "The download stopped"), ("untaught", "wake.teach", "less often"),
                      ("teaching", "wake.teach", "2 of 5"), ("listening", "wake.line", "Listening"), ("paused", "wake.line", "call"), ("failed", "wake.line", "couldn’t start")]
        for (mode, appearance) in [("light", XCUIDevice.Appearance.light), ("dark", .dark)] {
            XCUIDevice.shared.appearance = appearance
            func save(_ name: String) throws {
                usleep(900_000)
                try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name)-\(mode).png"))
            }
            for (scene, id, text) in scenes {
                launch(scene)
                waitFor(id, text, 20)
                usleep(900_000)  // the scroll to the section
                try save(scene)
                if scene == "listening" { _ = show("wake.truths"); try save("listening-end") }
            }
            launch("teaching")
            waitFor("wake.teach", "2 of 5", 20)
            openTeaching()
            try save("teach-start")
            element("teach.button").tap()
            for (name, row, text) in [("teach-listening", "teach.row.3", "Same as before"), ("teach-refused", "teach.row.4", "Not clear"),
                                      ("", "teach.row.4", "Just as you typed it"), ("teach-done", "teach.note", "all five")] {
                waitFor("teach.button", "Tap, Then Say It")
                element("teach.button").tap()
                if name == "teach-listening" { try save(name) }
                waitFor(row, text)
                if ["teach-refused", "teach-done"].contains(name) { try save(name) }
            }
            launch("model")
            waitFor("wake.step", "listening model", 20)
            element("wake.stepAction").tap()
            try save("question")
            launch("listening")
            waitFor("wake.chat", "A new chat", 20)
            show("wake.chat").tap()
            XCTAssertTrue(element("wakeChat.recent").waitForExistence(timeout: 10))
            try save("chat")
        }
    }

    /// The largest type, page by page to the end of the section: nothing cut, nothing behind dots. For looking at too.
    func testShotsInTheLargestType() throws {
        guard let folder = ProcessInfo.processInfo.environment["HM_SHOTS"] else { throw XCTSkip("HM_SHOTS is not set") }
        let largest = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        func save(_ name: String) throws {
            usleep(900_000)
            try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent("largest-\(name)-light.png"))
        }
        launch("denied", scroll: "wakePhrase", largest)
        waitFor("wake.switch", "Listen for a wake phrase", 20)
        _ = show("wake.stepAction")
        try save("step")
        launch("teaching", scroll: "wakePhrase", largest)
        waitFor("wake.switch", "Listen for a wake phrase", 20)
        usleep(900_000)
        for page in 1...10 {
            try save("\(page)")
            let end = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'FluidInference'")).firstMatch
            if end.exists, end.frame.maxY < app.frame.maxY - 90 { break }
            app.swipeUp(velocity: 600)
        }
        launch("teaching", largest)
        openTeaching()
        for page in 1...4 { try save("teach-\(page)"); app.swipeUp(velocity: 250) }
    }
}
