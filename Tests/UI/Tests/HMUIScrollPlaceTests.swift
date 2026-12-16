import XCTest

/// The transcript's two hard promises, as UI tests: (I2) what is on screen stays put while new messages stream in
/// below and rows change height, and (I3) a flick through never-drawn history has no frame where the content moved
/// against the finger or jumped. Both read the app's DEBUG probe (`-HMScrollProbe`), which samples every frame.
/// Compare against origin/main with the same DEBUG probe and fixtures applied, not against a missing probe.
final class HMUIScrollPlaceTests: XCTestCase {
    let bundle = "com.example.hermesmobile"
    let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("hmui-scroll-\(UUID().uuidString)")

    override func setUpWithError() throws {
        continueAfterFailure = true
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { Quiescence.skip = false }

    private func launch(_ name: String, _ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launchArguments = ["-HMDemo", "1", "-HMNoWhatsNew", "1", "-appTheme", "thermocline",
                               "-HMOpenChat", "default/demo-thermocline", "-HMDemoLong", "600", "-HMDemoMixed", "YES",
                               "-HMScrollProbe", name, "-HMScrollProbeOut", dir] + extra
        app.launch()
        return app
    }

    private func path(_ name: String, _ suffix: String) -> String {
        (dir as NSString).appendingPathComponent(name + suffix)
    }

    private func flick(_ app: XCUIApplication, from y0: CGFloat, to y1: CGFloat, speed: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: y0))
            .press(forDuration: 0.02,
                   thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: y1)),
                   withVelocity: XCUIGestureVelocity(rawValue: speed), thenHoldForDuration: 0)
    }

    private func state(_ name: String) -> (o: Double, min: Double, max: Double, rest: Bool)? {
        guard let data = FileManager.default.contents(atPath: path(name, ".state.json")),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let o = j["o"] as? Double, let min = j["min"] as? Double, let max = j["max"] as? Double,
              let rest = j["rest"] as? Bool else { return nil }
        return (o, min, max, rest)
    }

    private func settle(_ name: String, timeout: TimeInterval = 40) {
        let end = Date().addingTimeInterval(timeout)
        var still: Date?
        var last: Double?
        while Date() < end {
            if let s = state(name), s.rest {
                if let l = last, abs(l - s.o) < 0.5 {
                    if still == nil { still = Date() }
                    if Date().timeIntervalSince(still!) >= 1.5 { return }
                } else { still = nil }
                last = s.o
            } else { still = nil }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTFail("\(name): the list never came to rest")
    }

    private func park(_ app: XCUIApplication, _ name: String) {
        for speed: CGFloat in [9000, 12000, 9000] {
            flick(app, from: 0.30, to: 0.72, speed: speed)
            Thread.sleep(forTimeInterval: 0.4)
        }
        settle(name)
    }

    /// The probe's frame lines, parsed into dictionaries (a line cut by terminate() is dropped).
    private func frames(_ name: String) -> [[String: Any]] {
        guard let text = try? String(contentsOfFile: path(name, ".jsonl"), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    private struct RowFrame {
        let screenY: Double
        let height: Double
    }

    private func rows(_ f: [String: Any]) -> [String: RowFrame] {
        guard let rows = f["r"] as? [[Any]] else { return [:] }
        var result: [String: RowFrame] = [:]
        for row in rows {
            // Wire format: id, window Y, content Y, height. The assertions measure screen motion.
            guard row.count == 4, let id = row[0] as? String, let screenY = row[1] as? Double,
                  let height = row[3] as? Double else { continue }
            result[id] = RowFrame(screenY: screenY, height: height)
        }
        return result
    }

    private func writeSum(_ f: [String: Any], _ kinds: Set<String>) -> Double {
        guard let w = f["w"] as? [[Any]] else { return 0 }
        return w.reduce(0) { sum, x in
            guard x.count >= 3, let kind = x[0] as? String, kinds.contains(kind),
                  let from = x[1] as? Double, let to = x[2] as? Double else { return sum }
            return sum + (to - from)
        }
    }

    private func num(_ f: [String: Any], _ key: String) -> Double { (f[key] as? Double) ?? 0 }
    private func flag(_ f: [String: Any], _ key: String) -> Bool { (f[key] as? Double) == 1 }

    private func moving(_ f: [String: Any]) -> Bool { flag(f, "tr") || flag(f, "dg") || flag(f, "dc") || flag(f, "fd") }

    struct ScrollMetrics {
        var parkedDrift = 0.0
        var parkedComparisons = 0
        var gestureComparisons = 0
        var parkedLost = 0
        var reversals = 0
        var unexplainedFrames = 0
    }

    /// The same measurements as Tests/UI/scroll_gate.py, kept small: parked drift (I2) and gesture-time motion (I3).
    private func analyze(_ name: String) -> ScrollMetrics {
        let view = frames(name).filter { $0["o"] != nil }
        var m = ScrollMetrics()
        guard view.count > 2 else { return m }
        var parkRef: [(String, Double)]?
        for pair in zip(view, view.dropFirst()) {
            let prev = pair.0, cur = pair.1
            let gesture = -writeSum(cur, ["f", "d"])
            var dScreen: Double?
            let a = rows(prev), b = rows(cur)
            let top = num(cur, "vt")
            let previousTop = num(prev, "vt")
            let common = a.filter { b[$0.key] != nil }
            if let ref = common.min(by: { abs($0.value.screenY - previousTop) < abs($1.value.screenY - previousTop) }),
               let current = b[ref.key] {
                dScreen = current.screenY - ref.value.screenY
            }
            if moving(prev) || moving(cur) {
                if let d = dScreen {
                    m.gestureComparisons += 1
                    let unexplained = abs(d - gesture)
                    if unexplained > 1 { m.unexplainedFrames += 1 }
                    if abs(gesture) >= 0.5, d * gesture < 0, abs(d) > 0.5 { m.reversals += 1 }
                }
            }
            let parked = !moving(prev) && !moving(cur) && num(cur, "fo") == 0 && num(prev, "fo") == 0
            if parked {
                let r = rows(cur)
                if parkRef == nil {
                    let crossing = r.filter { $0.value.screenY <= top && top < $0.value.screenY + $0.value.height }
                    let below = r.filter { $0.value.screenY > top }.sorted { $0.value.screenY < $1.value.screenY }
                    parkRef = (Array(crossing.prefix(1)) + below.prefix(1)).map { ($0.key, $0.value.screenY) }
                } else if let refs = parkRef {
                    for (rid, y) in refs {
                        if let v = r[rid] {
                            m.parkedComparisons += 1
                            m.parkedDrift = max(m.parkedDrift, abs(v.screenY - y))
                        } else if !r.isEmpty { m.parkedLost += 1 }
                    }
                }
            } else {
                parkRef = nil
            }
        }
        return m
    }

    /// I2: parked in history while a reply streams in below (and its thinking grows the working row), nothing the
    /// reader looks at may move by more than a point.
    func testReadingPlaceHoldsWhileReplyStreamsBelow() {
        Quiescence.skip = true
        let go = (dir as NSString).appendingPathComponent("i2.go")
        let app = launch("i2", ["-HMDemoLive", "1", "-HMDemoThinkingStream", "YES", "-HMDemoThinkingEvery", "0.15",
                                "-hm.streamThinking", "YES", "-HMDemoReplyStream", "YES", "-HMDemoReplyWait", go])
        settle("i2")
        park(app, "i2")
        Thread.sleep(forTimeInterval: 1)
        FileManager.default.createFile(atPath: go, contents: Data())
        Thread.sleep(forTimeInterval: 2)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 4)
        app.activate()
        Thread.sleep(forTimeInterval: 6)
        app.terminate()
        let m = analyze("i2")
        print("HMScroll I2: drift=\(m.parkedDrift) pt, lost=\(m.parkedLost), comparisons=\(m.parkedComparisons)")
        XCTAssertGreaterThan(m.parkedComparisons, 30, "measured the same parked row across real frames")
        XCTAssertLessThanOrEqual(m.parkedDrift, 1.0, "parked drift \(m.parkedDrift) pt exceeds 1 pt")
        XCTAssertEqual(m.parkedLost, 0, "the parked row vanished \(m.parkedLost) times")
    }

    /// I2 when the viewport resizes: parked in history, the keyboard opens and closes (the composer grows and shrinks
    /// with it). The reading row holds its place on screen. Before the fix a resize moved the row crossing the top
    /// edge by however far it stuck out above the band (183 pt in one gate run), in the wrong direction.
    func testReadingPlaceHoldsWhileKeyboardResizesViewport() {
        Quiescence.skip = true
        let app = launch("i2k", [])
        settle("i2k", timeout: 60)
        park(app, "i2k")
        Thread.sleep(forTimeInterval: 1)
        let box = app.textViews.firstMatch
        XCTAssertTrue(box.waitForExistence(timeout: 5))
        box.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "the keyboard opened")
        Thread.sleep(forTimeInterval: 2)
        app.buttons["Hide keyboard"].tap()
        Thread.sleep(forTimeInterval: 2)
        app.terminate()
        let m = analyze("i2k")
        print("HMScroll I2k: drift=\(m.parkedDrift) pt, lost=\(m.parkedLost), comparisons=\(m.parkedComparisons)")
        XCTAssertGreaterThan(m.parkedComparisons, 30, "measured the same parked row across real frames")
        XCTAssertLessThanOrEqual(m.parkedDrift, 1.0, "parked drift \(m.parkedDrift) pt exceeds 1 pt")
        XCTAssertEqual(m.parkedLost, 0, "the parked row vanished \(m.parkedLost) times")
    }

    /// I3: flick up through never-drawn history, with new flicks landing while the list still decelerates. No frame
    /// may move content against the gesture or jump more than a point beyond it.
    func testFlickThroughHistoryHasNoReversals() {
        Quiescence.skip = true
        let app = launch("i3", [])
        settle("i3", timeout: 60)
        let speeds: [CGFloat] = [9000, 16000, 12000, 22000, 15000]
        for i in 0..<12 {
            if i == 5 {
                flick(app, from: 0.30, to: 0.72, speed: 12000)
                Thread.sleep(forTimeInterval: 0.35)
                flick(app, from: 0.72, to: 0.30, speed: 9000)
                Thread.sleep(forTimeInterval: 1.0)
                continue
            }
            flick(app, from: 0.30, to: 0.72, speed: speeds[i % speeds.count])
            Thread.sleep(forTimeInterval: 0.45)
            if let s = state("i3"), s.o <= s.min + 1 { break }
        }
        app.terminate()
        let m = analyze("i3")
        print("HMScroll I3: reversals=\(m.reversals), unexplained=\(m.unexplainedFrames), comparisons=\(m.gestureComparisons)")
        XCTAssertGreaterThan(m.gestureComparisons, 30, "measured moving rows throughout the flicks")
        XCTAssertEqual(m.reversals, 0, "\(m.reversals) frames moved against the flick")
        XCTAssertEqual(m.unexplainedFrames, 0, "\(m.unexplainedFrames) frames jumped beyond the gesture")
    }
}
