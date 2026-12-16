import Foundation

/// Scroll diagnostics count what a real phone did: gestures, app-made scrolls by reason, scrolls that fought a
/// finger, unexplained jumps while reading, and the size of coordinate changes that held a row still.
@MainActor
func runScrollDiagnostics() throws {
    func check(_ ok: Bool, _ what: String) { precondition(ok, what) }
    var eligible = true
    let d = ScrollDiagnostics(sharing: true, eligible: { eligible })
    var now = Date().addingTimeInterval(5)
    d.clock = { now }
    d.reset()
    check(d.take() == nil, "nothing counted: no report")

    d.visit()
    d.gesture()
    d.moved(.land, touching: false)
    d.moved(.reveal, touching: true)  // a fight: the app moved the list under a finger
    check(d.pending.fights == 1 && d.pending.moves[.reveal] == 1, "fights are counted with their move")

    // A big step right after an app-made scroll is explained by it.
    now += 0.2
    d.step(offsetChange: 300, reading: true, touching: false)
    check(d.pending.jumps == 0, "an app-made scroll explains the step")
    // The same step with nothing behind it, while reading, is a jump.
    now += 1
    d.step(offsetChange: -300, reading: true, touching: false)
    check(d.pending.jumps == 1, "unexplained step while reading is a jump")
    // Fingers, flicks, following and small steps never count.
    d.step(offsetChange: 300, reading: true, touching: true)
    d.step(offsetChange: 300, reading: false, touching: false)
    d.step(offsetChange: ScrollDiagnostics.jumpPoints - 1, reading: true, touching: false)
    check(d.pending.jumps == 1, "only unexplained big steps while reading count")

    for drift in [0.5, -1.9, 5, -40, 250] { d.rebased(by: drift) }
    check(d.pending.restore == [2, 1, 1, 1], "rebase buckets: \(d.pending.restore)")
    check(d.pending.fights == 1 && d.pending.moves.count == 2, "a rebase is not an application scroll")
    d.hitches(9, measuredSince: now.addingTimeInterval(-60))
    check(d.pending.hitchRatio == nil, "discard aggregate metrics that include a previous gateway or demo")
    d.hitches(4.567, measuredSince: now)
    for bad in [Double.nan, .infinity, -.infinity, -1, 1001] { d.hitches(bad, measuredSince: now) }

    let report = d.take()!
    check(d.take() == nil, "taking a report clears it")
    let body = report.body(id: "r1", version: "1.0.3", build: "81", os: "27.2", model: "iPhone17,1")
    check(body["hitch_ratio"] as? Double == 4.57, "hitch ratio rounded to 2 places")
    check((body["moves"] as? [String: Int]) == ["land": 1, "reveal": 1], "moves keyed by reason")
    check(body["v"] as? Int == 1 && body["gestures"] as? Int == 1 && body["jumps"] as? Int == 1, "counts in the body")
    // The body must be valid JSON with only the keys the bridge accepts (Bridge/bridge_diagnostics.py).
    let keys = Set(body.keys)
    check(keys == ["v", "id", "version", "build", "os", "model", "visits", "gestures", "fights", "jumps", "lost",
                   "restore", "moves", "hitch_ratio"], "body keys: \(keys.sorted())")
    check(JSONSerialization.isValidJSONObject(body), "the body serializes")

    // A report whose answer never came is sent again as the same report (same id: the Mac counts it once), and
    // what was counted meanwhile waits for the one after.
    d.gesture(); d.anchorLost()
    var ids = ["first", "second"]
    let sent = d.nextToSend { ids.removeFirst() }!
    check(sent.id == "first" && sent.report.gestures == 1 && sent.report.lost == 1, "a new report takes what was counted")
    d.gesture()
    let again = d.nextToSend { ids.removeFirst() }!
    check(again.id == "first" && again.report == sent.report, "an unconfirmed report is retried unchanged")
    d.settled("first")
    let next = d.nextToSend { ids.removeFirst() }!
    check(next.id == "second" && next.report.gestures == 1, "then the newer counts go, under a new id")
    d.settled("second")
    check(d.nextToSend() == nil, "nothing left to send")

    // Off means off: nothing is counted, and turning it off drops what was.
    d.gesture()
    d.sharing = false
    check(d.pending.isEmpty && d.nextToSend() == nil, "turning sharing off drops what was counted")
    d.visit(); d.gesture(); d.moved(.land, touching: true); d.rebased(by: 50); d.anchorLost(); d.hitches(9, measuredSince: now)
    d.step(offsetChange: 500, reading: true, touching: false)
    check(d.pending.isEmpty, "nothing is counted while sharing is off")
    d.sharing = true
    d.gesture()
    _ = d.nextToSend()
    d.visit()
    d.reset()
    check(d.pending.isEmpty && d.unconfirmed == nil && d.lastMove == .distantPast, "gateway transition drops reports and gesture state")
    eligible = false
    d.visit(); d.gesture(); d.anchorLost(); d.moved(.jump, touching: true); d.rebased(by: 30)
    d.hitches(5, measuredSince: now)
    d.step(offsetChange: 500, reading: true, touching: false)
    check(d.pending.isEmpty && d.nextToSend() == nil, "sample and signed-out sessions cannot collect")
    #if !DEBUG
    check(!ScrollDiagnostics.onByDefault, "all release distributions default to off")
    #endif
    let suite = "diagnostics-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    var credentials = [String: String]()
    let accounts = SavedGateways(defaults: defaults, read: { credentials[$0] },
                                write: { credentials[$0] = $1; return true },
                                remove: { credentials.removeValue(forKey: $0); return true })
    let app = AppModel(accounts: accounts)
    let real = ScrollDiagnostics.shared
    real.sharing = true
    let first = GatewayLogin(server: URL(string: "https://diagnostics-a.invalid")!, token: "test")
    let second = GatewayLogin(server: URL(string: "https://diagnostics-b.invalid")!, token: "test")
    try app.connect(first)
    real.visit()
    check(real.nextToSend() != nil, "first gateway has a report")
    try app.connect(second)
    check(real.nextToSend() == nil, "second gateway does not inherit first gateway measurements")
    real.gesture()
    try app.switchGateway(first.server)
    check(real.nextToSend() == nil, "switching saved gateways clears counts")
    app.enterSample()
    real.visit()
    check(real.pending.isEmpty, "production counters ignore sample mode")
    app.leaveSample()
    real.visit()
    app.signOut()
    real.gesture()
    check(real.pending.isEmpty && real.unconfirmed == nil, "signing out discards counts and stops counting")

    UserDefaults.standard.removeObject(forKey: ScrollDiagnostics.defaultsKey)
    print("ScrollDiagnostics: all checks passed")
}

@main
enum ScrollDiagnosticsTests {
    @MainActor static func main() throws { try runScrollDiagnostics() }
}
