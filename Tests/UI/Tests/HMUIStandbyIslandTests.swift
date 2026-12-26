import XCTest

/// The wake phrase's card in the Dynamic Island and on the Lock Screen (docs/system-surfaces.md), read from SpringBoard: the real
/// center, engine and ActivityKit, with a file in place of the voice. Needs a simulator with a Dynamic Island and, once,
/// `xcrun simctl privacy <udid> grant microphone com.example.hermesmobile`. It takes about seven minutes, most of them waiting
/// for iOS, so it runs only with HM_SHOTS=<folder> (TEST_RUNNER_HM_SHOTS for xcodebuild), where it saves what it looked at.
final class HMUIStandbyIslandTests: XCTestCase {
    private let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private let app = XCUIApplication(bundleIdentifier: "com.example.hermesmobile")
    private let listening = "Listening for your wake phrase", paused = "Wake phrase is paused"
    private var folder = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard let path = ProcessInfo.processInfo.environment["HM_SHOTS"] else { throw XCTSkip("HM_SHOTS is not set") }
        folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        unlock()
    }

    override func tearDown() {
        // The next launch takes the card of this one away.
        app.launchArguments = ["-HMNoWhatsNew", "1"]
        if folder.path != "/" { app.launch(); sleep(2); app.terminate() }
    }

    func testListensPausesAndListensAgain() throws {
        try launch("-HMStandbyInterruptAt", "30", "-HMStandbyInterruptFor", "45")
        try look("listening", says: listening, "Say it to talk to Hermes.")
        wait("the interruption", 40) { self.says(self.paused) }
        try look("paused", says: paused, "Another app has the microphone.")
        XCTAssertFalse(says(listening))
        wait("the microphone is back", 60) { self.says(self.listening) }
        try save("back-compact")
        island.tap()
        wait("a tap opens the app", 10) { self.app.state == .runningForeground }
    }

    /// iOS marks a card as out of date two minutes after its last update at the earliest, so this waits.
    func testAnAppThatDiedMayHaveStopped() throws {
        try launch("-HMStandbyBeat", "10")
        app.terminate()
        wait("out of date", 160) { self.says("Wake phrase may have stopped") }
        try look("stale", says: "Wake phrase may have stopped", "Open Prometheus to check.")
        XCTAssertFalse(says(listening))
        app.launchArguments = ["-HMNoWhatsNew", "1"]  // Standby is off in this launch, and what is left of the last one goes
        app.launch()
        XCUIDevice.shared.press(.home)
        wait("the leftover is gone", 10) { !self.says("Wake phrase") && !self.says(self.listening) }
    }

    func testASwipeIsRespected() throws {
        try launch()
        lock()
        let card = text(listening)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).press(forDuration: 0.05, thenDragTo: board.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.82)))
        wait("it goes", 5) { !self.says(self.listening) }
        unlock()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        sleep(3)
        XCUIDevice.shared.press(.home)
        sleep(3)
        XCTAssertFalse(says(listening), "no card before the next arming")
        try save("swiped-compact")
        try launch()  // that is one
    }

    func testARunningTurnGoesFirst() throws {
        try launch("-HMDemo", "1", "-HMDemoLive", "1", "-HMDemoFinishAfter", "30", "-HMOpenChat", "default/demo-thermocline", shows: "Working")
        XCTAssertFalse(says(listening), "the turn has the island")
        try save("turn-compact")
        lock()
        try save("turn-lock")
        unlock()
        wait("the reply is done, and the ear is back", 45) { self.says(self.listening) }
        try save("turn-done-compact")
        lock()
        XCTAssertTrue(text("Reply ready").waitForExistence(timeout: 5), "and the turn keeps its own card")
        try save("turn-done-lock")
    }

    /// With two minutes in place of iOS's eight hours.
    func testItGoesBeforeIOSEndsIt() throws {
        try launch("-HMStandbyBeat", "10", "-HMStandbyCardLasts", "120")
        wait("the card has gone", 90) { !self.says(self.listening) }
        try save("expired-compact")
        lock()
        XCTAssertTrue(text("Wake phrase was on at").waitForExistence(timeout: 5))
        try save("expired-lock")
        unlock()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        sleep(2)
        XCUIDevice.shared.press(.home)
        wait("a new one", 10) { self.says(self.listening) }
        lock()
        XCTAssertTrue(text(listening).waitForExistence(timeout: 5))
        XCTAssertFalse(says("Wake phrase was on at"), "never two")
    }

    // MARK: hands and eyes

    /// Standby arms with the app open. Then he goes home, and the island shows it.
    private func launch(_ extra: String..., shows: String? = nil) throws {
        app.launchArguments = ["-HMNoWhatsNew", "1", "-appTheme", "thermocline", "-HMStandbyArm", "1", "-HMStandbyScriptWake", "99999"] + extra
        app.launchEnvironment = ["HMStandbyWav": try noise()]
        app.launch()
        sleep(6)
        XCUIDevice.shared.press(.home)
        wait("Standby armed and shows it. Is the microphone allowed?", 15) { self.says(shows ?? self.listening) }
    }

    /// The compact island, held open, and the Lock Screen.
    private func look(_ name: String, says title: String, _ detail: String) throws {
        XCTAssertTrue(says(title))
        try save(name + "-compact")
        island.press(forDuration: 1.2)
        XCTAssertTrue(text(detail).waitForExistence(timeout: 5), "held open: \(detail)")
        try save(name + "-expanded")
        XCUIDevice.shared.press(.home)
        lock()
        XCTAssertTrue(text(title).waitForExistence(timeout: 5) && says(detail), "Lock Screen: \(title) \(detail)")
        try save(name + "-lock")
        unlock()
    }

    private var island: XCUICoordinate { board.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.037)) }

    private func text(_ start: String) -> XCUIElement { board.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", start)).firstMatch }
    private func says(_ start: String) -> Bool { text(start).exists }

    private func wait(_ what: String, _ timeout: TimeInterval, _ done: @escaping () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if done() { return }; usleep(300_000) }
        XCTFail("\(what)\n\(board.debugDescription)")
    }

    private func pressLock() { XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton")) }

    /// Off and on again: pressed too soon, the second time leaves the dimmed screen on. iOS asks on the first cards of an app
    /// whether it may show them.
    private func lock() {
        pressLock(); sleep(3); pressLock(); sleep(2)
        for answer in ["Always Allow", "Allow"] where board.buttons[answer].exists { board.buttons[answer].tap(); sleep(1) }
    }

    private func unlock() { for _ in 0..<2 { XCUIDevice.shared.press(.home); sleep(1) } }

    private func save(_ name: String) throws {
        usleep(900_000)
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: folder.appendingPathComponent(name + ".png"))
    }

    /// Ten seconds of quiet noise, 16 kHz mono.
    private func noise() throws -> String {
        var data = Data("RIFF".utf8)
        func put(_ value: UInt32, _ bytes: Int) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0.prefix(bytes)) } }
        let count: UInt32 = 160_000
        put(36 + count * 2, 4); data += Data("WAVEfmt ".utf8)
        for (value, bytes) in [(16, 4), (1, 2), (1, 2), (16_000, 4), (32_000, 4), (2, 2), (16, 2)] as [(UInt32, Int)] { put(value, bytes) }
        data += Data("data".utf8); put(count * 2, 4)
        for _ in 0..<count { put(UInt32(UInt16(bitPattern: Int16.random(in: -300...300))), 2) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("standby-island.wav")
        try data.write(to: file)
        return file.path
    }
}
