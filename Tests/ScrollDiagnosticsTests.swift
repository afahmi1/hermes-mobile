import Foundation

/// Scroll diagnostics count what a real phone did: gestures, app-made scrolls by reason, scrolls that fought a
/// finger, unexplained jumps while reading, and how far the reader's row drifted before it was put back.
@MainActor
func runScrollDiagnostics() {
    func check(_ ok: Bool, _ what: String) { precondition(ok, what) }
    let d = ScrollDiagnostics(sharing: true)
    var now = Date(timeIntervalSince1970: 1_000)
    d.clock = { now }
    check(d.take() == nil, "nothing counted: no report")

    d.visit()
    d.gesture()
    d.moved(.settle, touching: false)
    d.moved(.restore, touching: true)  // a fight: the app moved the list under a finger
    check(d.pending.fights == 1 && d.pending.moves[.restore] == 1, "fights are counted with their move")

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

    for drift in [0.5, -1.9, 5, -40, 250] { d.restored(drift: drift) }
    check(d.pending.restore == [2, 1, 1, 1], "drift buckets: \(d.pending.restore)")
    d.hitches(4.567)

    let report = d.take()!
    check(d.take() == nil, "taking a report clears it")
    let body = report.body(id: "r1", version: "1.0.3", build: "81", os: "27.2", model: "iPhone17,1")
    check(body["hitch_ratio"] as? Double == 4.57, "hitch ratio rounded to 2 places")
    check((body["moves"] as? [String: Int]) == ["settle": 1, "restore": 1], "moves keyed by reason")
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
    d.visit(); d.gesture(); d.moved(.land, touching: true); d.restored(drift: 50); d.anchorLost(); d.hitches(9)
    d.step(offsetChange: 500, reading: true, touching: false)
    check(d.pending.isEmpty, "nothing is counted while sharing is off")
    UserDefaults.standard.removeObject(forKey: ScrollDiagnostics.defaultsKey)
    print("ScrollDiagnostics: all checks passed")
}

@main
enum ScrollDiagnosticsTests {
    static func main() async { await runScrollDiagnostics() }
}
