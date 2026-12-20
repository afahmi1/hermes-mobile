import XCTest

/// Reply media from a real (scratch) bridge, not demo mode. `Tests/media_sim_probe.py` starts a scratch bridge with a
/// fake gateway, writes a chat whose replies hand over files with MEDIA: lines, and runs this test with the sign-in
/// passed as TEST_RUNNER_HM_MEDIA_* variables. Run any other way, it skips.
///
/// Screenshots: the test writes `<shots>/<step>.ready` and waits for the probe to answer with
/// `xcrun simctl io <udid> screenshot <shots>/<step>.png`. Without an answer it saves its own XCUIScreen capture.
final class HMUIMediaTests: XCTestCase {
    let bundle = "com.example.hermesmobile"
    private var shots: URL!
    private var notes: [[String: String]] = []

    override func setUp() { continueAfterFailure = true }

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
        let first = element(app, files.first ?? "")
        XCTAssertTrue(first.waitForExistence(timeout: 30), "the newest reply file never showed")
        sleep(3)  // posters load
        shot("1-chat", app)
        for (n, name) in files.enumerated() {
            let row = element(app, name)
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

    /// The player row for a file: its accessibility label names the file.
    private func element(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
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
                      "value": row.exists ? "\(row.value ?? "")" : "", "frame": row.exists ? "\(row.frame)" : ""])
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
