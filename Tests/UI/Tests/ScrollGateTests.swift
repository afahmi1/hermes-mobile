import XCTest

/// The scroll gate's scenarios, driven with real touches. `Tests/UI/scroll-gate.sh` runs them with HM_SCROLL_GATE set
/// and reads what the app's DEBUG probe (`-HMScrollProbe`) recorded; `Tests/UI/scroll_gate.py` turns that into one
/// number per invariant. Without HM_SCROLL_GATE every test here is skipped, so `run-ui.sh` stays quick.
final class ScrollGateTests: XCTestCase {
    let bundle = "com.example.hermesmobile"
    var env: [String: String] { ProcessInfo.processInfo.environment }
    var dir: String { env["HM_PROBE_DIR"] ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("scroll-probe") }
    var long: String { env["HM_GATE_LONG"] ?? "600" }

    override func setUpWithError() throws {
        continueAfterFailure = true
        try XCTSkipUnless(env["HM_SCROLL_GATE"] != nil, "run by Tests/UI/scroll-gate.sh")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        Quiescence.skip = true
    }

    override func tearDown() { Quiescence.skip = false }

    static let live = ["-HMDemoLive", "1", "-HMDemoThinkingStream", "YES", "-HMDemoThinkingEvery", "0.15",
                       "-hm.streamThinking", "YES", "-HMDemoReplyStream", "YES"]

    private func launch(_ name: String, _ extra: [String] = []) -> XCUIApplication {
        for suffix in [".jsonl", ".state.json", ".stacks.txt", ".go"] {
            try? FileManager.default.removeItem(atPath: path(name + suffix))
        }
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launchArguments = ["-HMDemo", "1", "-HMNoWhatsNew", "1", "-appTheme", "thermocline",
                               "-HMOpenChat", "default/demo-thermocline", "-HMDemoLong", long, "-HMDemoMixed", "YES",
                               "-HMScrollProbe", name, "-HMScrollProbeOut", dir] + extra
        app.launch()
        return app
    }

    private func path(_ file: String) -> String { (dir as NSString).appendingPathComponent(file) }

    struct State: Decodable { let o: Double; let min: Double; let max: Double; let rest: Bool; let following: Bool }

    private func state(_ name: String) -> State? {
        guard let data = FileManager.default.contents(atPath: path(name + ".state.json")) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    /// Waits until the chat has landed and held still for `quiet` seconds.
    private func settle(_ name: String, quiet: TimeInterval = 1.5, timeout: TimeInterval = 30) {
        let end = Date().addingTimeInterval(timeout)
        var still: Date?
        var last: Double?
        while Date() < end {
            if let s = state(name), s.rest {
                if let l = last, abs(l - s.o) < 0.5 {
                    if still == nil { still = Date() }
                    if Date().timeIntervalSince(still!) >= quiet { return }
                } else { still = nil }
                last = s.o
            } else { still = nil }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTFail("\(name): the list never came to rest")
    }

    /// One drag between two heights (fractions of the screen) at `speed` points a second. A flick lets go at speed;
    /// a drag holds at the end first, so iOS does not fling.
    private func drag(_ app: XCUIApplication, from y0: CGFloat, to y1: CGFloat, speed: CGFloat, hold: TimeInterval = 0) {
        let a = app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: y0))
        let b = app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: y1))
        a.press(forDuration: 0.02, thenDragTo: b, withVelocity: XCUIGestureVelocity(rawValue: speed), thenHoldForDuration: hold)
    }

    /// Content toward older messages: the finger moves down the screen.
    private func flickOlder(_ app: XCUIApplication, _ speed: CGFloat) { drag(app, from: 0.30, to: 0.72, speed: speed) }
    private func flickNewer(_ app: XCUIApplication, _ speed: CGFloat) { drag(app, from: 0.72, to: 0.30, speed: speed) }

    /// Parks well inside the mixed history, where photos are still arriving when the list comes to rest.
    private func park(_ app: XCUIApplication, _ name: String) {
        for speed: CGFloat in [9000, 12000, 9000] {
            flickOlder(app, speed)
            Thread.sleep(forTimeInterval: 0.4)
        }
        settle(name)
    }

    private func go(_ name: String) { FileManager.default.createFile(atPath: path(name + ".go"), contents: Data()) }
    private func finish(_ app: XCUIApplication, _ name: String) {
        Thread.sleep(forTimeInterval: 0.6)   // the probe writes every 12 frames
        app.terminate()
        XCTAssertNotNil(FileManager.default.contents(atPath: path(name + ".jsonl")), "\(name): no probe output")
    }

    /// a. Open at the bottom, flick to the very top through history never drawn, then back down. Flicks come every
    /// half second, so most land while the list is still decelerating (iOS adds their speeds), speeds vary, and one
    /// reverses direction mid-deceleration.
    func testGateA_FlickThroughHistory() {
        let app = launch("a")
        settle("a", quiet: 2)
        let speeds: [CGFloat] = [12000, 25000, 18000, 30000, 20000]
        for i in 0..<120 {
            if i == 6 {
                flickOlder(app, 5000)
                Thread.sleep(forTimeInterval: 0.35)
                flickNewer(app, 4000)
                Thread.sleep(forTimeInterval: 1.5)
                continue
            }
            flickOlder(app, speeds[i % speeds.count])
            Thread.sleep(forTimeInterval: 0.45)
            if let s = state("a"), s.o <= s.min + 1 { break }
        }
        settle("a")
        for i in 0..<120 {
            flickNewer(app, speeds[(i + 2) % speeds.count])
            Thread.sleep(forTimeInterval: 0.45)
            if let s = state("a"), s.o >= s.max - 1 { break }
        }
        settle("a")
        finish(app, "a")
    }

    /// b. Parked in history while a reply (and its thinking) streams in below for 20 s, no finger.
    func testGateB_ParkedWhileStreaming() {
        let app = launch("b", Self.live + ["-HMDemoReplyWait", path("b.go")])
        settle("b", quiet: 2)
        park(app, "b")
        Thread.sleep(forTimeInterval: 1)
        go("b")
        Thread.sleep(forTimeInterval: 20)
        finish(app, "b")
    }

    /// c. Parked in history, slow drags both ways while the reply streams.
    func testGateC_SlowDragWhileStreaming() {
        let app = launch("c", Self.live + ["-HMDemoReplyWait", path("c.go")])
        settle("c", quiet: 2)
        park(app, "c")
        go("c")
        Thread.sleep(forTimeInterval: 1.5)
        for i in 0..<6 {
            if i % 2 == 0 { drag(app, from: 0.40, to: 0.58, speed: 120, hold: 0.4) }
            else { drag(app, from: 0.58, to: 0.42, speed: 160, hold: 0.4) }
            Thread.sleep(forTimeInterval: 1.5)
        }
        Thread.sleep(forTimeInterval: 2)
        finish(app, "c")
    }

    /// d. At the bottom, following a streaming reply for 20 s.
    func testGateD_FollowStream() {
        let app = launch("d", Self.live)
        Thread.sleep(forTimeInterval: 3)   // open, land, and the stream picks up; the list moves while it grows
        Thread.sleep(forTimeInterval: 20)
        finish(app, "d")
    }

    /// e. Parked, the app goes to the background while the reply streams, then comes back.
    func testGateE_BackgroundReturn() {
        let app = launch("e", Self.live + ["-HMDemoReplyWait", path("e.go")])
        settle("e", quiet: 2)
        park(app, "e")
        Thread.sleep(forTimeInterval: 1)
        go("e")
        Thread.sleep(forTimeInterval: 2)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 4)
        app.activate()
        Thread.sleep(forTimeInterval: 6)
        finish(app, "e")
    }
}

/// XCUITest waits for the app to go idle before and after every touch, which includes the whole deceleration of a
/// flick: two gestures can then never overlap a moving list, the case the person feels most. While `skip` is set,
/// `XCUIApplicationProcess` reports that both waits are to be skipped (its own option, read through the runtime).
enum Quiescence {
    static var skip = false {
        didSet { _ = installed }
    }

    private static let installed: Void = {
        guard let cls = NSClassFromString("XCUIApplicationProcess") else { return }
        for name in ["shouldSkipPreEventQuiescence", "shouldSkipPostEventQuiescence"] {
            let sel = NSSelectorFromString(name)
            guard let m = class_getInstanceMethod(cls, sel) else { continue }
            typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
            let original = unsafeBitCast(method_getImplementation(m), to: Getter.self)
            let block: @convention(block) (AnyObject) -> Bool = { obj in Quiescence.skip || original(obj, sel) }
            method_setImplementation(m, imp_implementationWithBlock(block))
        }
    }()
}
