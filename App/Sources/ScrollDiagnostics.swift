import Foundation
import Observation

/// Counts how the chat list moved on a real phone, so scroll feel can be judged from evidence instead of one
/// screen recording. Nothing here holds chat text, row ids or chat names: only counts, a size histogram, the app
/// version and iOS's own scroll-hitch figure.
///
/// The report goes to the signed-in gateway (your own Mac, `POST /m/diagnostics/scroll`, bridge `diagnostics_v1`)
/// and nowhere else, only while "Share scroll diagnostics with your Mac" is on in Settings. It is on by default
/// for Debug builds and off for all Release builds. Read it on the Mac with
/// `python3 Bridge/bridge_diagnostics.py`.
///
/// What the counts mean:
/// - `gestures`: touches that moved the chat list more than a few points (taps don't count).
/// - `moves`: scrolls the app made itself, by reason (land on the newest message, settle while rows measure,
///   snap to a streaming reply, the Latest button, restore the reader's row, reveal a row, rescue from past the end).
/// - `fights`: an app-made scroll while a finger was down or a flick was still moving. Should be 0; any is a jerk.
/// - `jumps`: the list moved more than `jumpPoints` in one step while you were reading, with no finger, no flick
///   and no app-made scroll in the previous half second. The "it jumped to the last block" symptom.
/// - `restore`: how far the reader's row had drifted when the app put it back (0-2, 2-20, 20-100, 100+ pt).
///   Large drifts are rows re-measuring above the reader; each one was a visible shift for a frame.
/// - `lost`: the row holding the reader's place stopped existing (a live reply replaced by its stored copy), so
///   the place had to be taken again from whatever was on screen.
/// Nothing is counted while sharing is off.
@MainActor
@Observable
final class ScrollDiagnostics {
    static let shared = ScrollDiagnostics()

    enum Move: String, CaseIterable, Sendable {
        case land, settle, snap, jump, restore, reveal, rescue
    }

    struct Report: Equatable, Sendable {
        var visits = 0
        var gestures = 0
        var moves: [Move: Int] = [:]
        var fights = 0
        var jumps = 0
        var lost = 0
        var restore = [0, 0, 0, 0]
        /// iOS's ms of scroll hitches per second of scrolling (MetricKit), when it last reported one.
        var hitchRatio: Double?

        var isEmpty: Bool {
            visits == 0 && gestures == 0 && moves.isEmpty && fights == 0 && jumps == 0 && lost == 0
                && restore.allSatisfy { $0 == 0 }
                && hitchRatio == nil
        }

        /// The JSON body the bridge stores (Bridge/bridge_diagnostics.py validates the same keys).
        /// `id` names this report, so one that is sent twice (the answer to the first try was lost) counts once.
        func body(id: String, version: String, build: String, os: String, model: String) -> [String: Any] {
            var out: [String: Any] = ["v": 1, "id": id, "version": version, "build": build, "os": os, "model": model,
                                      "visits": visits, "gestures": gestures, "fights": fights, "jumps": jumps,
                                      "lost": lost, "restore": restore,
                                      "moves": Dictionary(uniqueKeysWithValues: moves.map { ($0.key.rawValue, $0.value) })]
            if let hitchRatio { out["hitch_ratio"] = (hitchRatio * 100).rounded() / 100 }
            return out
        }
    }

    /// One frame's offset change bigger than this, unexplained, counts as a jump.
    static let jumpPoints: Double = 40
    /// App-made scrolls this recent explain an offset change.
    static let explainWindow: TimeInterval = 0.5
    static let defaultsKey = "HMScrollDiagnostics"

    static func bucket(_ drift: Double) -> Int {
        switch abs(drift) {
        case ..<2: 0
        case ..<20: 1
        case ..<100: 2
        default: 3
        }
    }

    @ObservationIgnored private(set) var pending = Report()
    @ObservationIgnored private(set) var lastMove = Date.distantPast
    @ObservationIgnored var clock: () -> Date = Date.init
    /// A report that was sent without hearing back, kept whole with its id so the next try is the same report.
    @ObservationIgnored private(set) var unconfirmed: (id: String, report: Report)?

    private let eligible: () -> Bool
    @ObservationIgnored private var periodStart = Date()

    private var collecting: Bool { sharing && eligible() }

    func reset() {
        pending = Report()
        unconfirmed = nil
        lastMove = .distantPast
        periodStart = clock()
    }

    /// Whether anything is counted and sent (Settings). Turning it off drops what was counted.
    var sharing: Bool {
        didSet {
            UserDefaults.standard.set(sharing, forKey: Self.defaultsKey)
            if sharing != oldValue { reset() }
        }
    }

    init(sharing: Bool? = nil, eligible: @escaping () -> Bool = { !DemoMode.isOn && API.shared.isSignedIn }) {
        self.eligible = eligible
        self.sharing = sharing ?? (UserDefaults.standard.object(forKey: Self.defaultsKey) as? Bool ?? Self.onByDefault)
    }

    /// All distribution builds require explicit opt-in, including TestFlight.
    static var onByDefault: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    func visit() { if collecting { pending.visits += 1 } }
    func gesture() { if collecting { pending.gestures += 1 } }
    func anchorLost() { if collecting { pending.lost += 1 } }

    /// The app scrolled the list itself. `touching`: a finger or a flick was moving it at the time.
    func moved(_ move: Move, touching: Bool) {
        guard collecting else { return }
        lastMove = clock()
        pending.moves[move, default: 0] += 1
        if touching { pending.fights += 1 }
    }

    /// The reader's row had drifted `drift` points when it was put back.
    func restored(drift: Double) {
        if collecting { pending.restore[Self.bucket(drift)] += 1 }
    }

    /// A row changed height where the reader could see it, and the same-pass hold moved the offset by `points` to
    /// keep the screen still (TranscriptController.hold). On the old lazy stack that distance was a visible jump for
    /// a frame, and the old counters missed it because no app code made the move. Counting the catch keeps the
    /// phone's numbers meaningful: any build where rows still re-measure under the reader shows up here.
    func caughtShift(points: Double) {
        guard collecting else { return }
        restored(drift: points)
        if points > Self.jumpPoints { pending.jumps += 1 }
    }

    /// One geometry step while reading. Counts a jump when nothing explains a big offset change.
    func step(offsetChange: Double, reading: Bool, touching: Bool) {
        guard reading, !touching, abs(offsetChange) > Self.jumpPoints,
              clock().timeIntervalSince(lastMove) > Self.explainWindow, collecting else { return }
        pending.jumps += 1
    }

    func hitches(_ ratio: Double, measuredSince start: Date) {
        guard collecting, start >= periodStart, ratio.isFinite, (0...1000).contains(ratio) else { return }
        pending.hitchRatio = ratio
    }

    /// Everything counted since the last report, cleared. Nil when there is nothing to say.
    func take() -> Report? {
        guard !pending.isEmpty else { return nil }
        defer { pending = Report() }
        return pending
    }

    /// The next report to send: the one still waiting for its answer (same id, so the Mac counts it once), or a
    /// new one from what was counted since. Nil when sharing is off or there is nothing to say.
    func nextToSend(newID: () -> String = { UUID().uuidString }) -> (id: String, report: Report)? {
        guard collecting else { return nil }
        if let unconfirmed { return unconfirmed }
        guard let report = take() else { return nil }
        unconfirmed = (newID(), report)
        return unconfirmed
    }

    /// The Mac has the report `id`, or will never take it (`keep` false): forget it. On a failed send it stays
    /// and is tried again as the same report.
    func settled(_ id: String) {
        if unconfirmed?.id == id { unconfirmed = nil }
    }
}

#if os(iOS)
import UIKit
import MetricKit

extension ScrollDiagnostics {
    /// Sends what was counted to the signed-in gateway, if sharing is on and the bridge stores reports. Called
    /// when the app leaves the foreground.
    func flush() {
        guard let (id, report) = nextToSend() else { return }
        let api = API.shared
        let info = Bundle.main.infoDictionary
        let body = report.body(id: id, version: info?["CFBundleShortVersionString"] as? String ?? "?",
                               build: info?["CFBundleVersion"] as? String ?? "?",
                               os: UIDevice.current.systemVersion, model: Self.model)
        // The app is on its way to the background: ask iOS for the few seconds the request needs.
        var time = UIBackgroundTaskIdentifier.invalid
        let finish = {
            guard time != .invalid else { return }
            UIApplication.shared.endBackgroundTask(time)
            time = .invalid
        }
        time = UIApplication.shared.beginBackgroundTask(withName: "Scroll diagnostics") { finish() }
        Task {
            defer { finish() }
            // Only an answer from the bridge decides. A failed request keeps the report for the next try.
            guard let caps = try? await api.capabilities(), collecting, unconfirmed?.id == id else { return }
            guard caps.features.contains("diagnostics_v1") else {
                return settled(id)  // an older bridge: drop it rather than grow a backlog it can never take
            }
            struct Stored: Decodable { let ok: Bool }
            if (try? await api.postJSON("/m/diagnostics/scroll", body: body, as: Stored.self))?.ok == true { settled(id) }
        }
    }

    /// "iPhone17,1": the hardware family, which matters for ProMotion and hitch rates. Not a device identifier.
    static var model: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

/// iOS's own measure of scroll smoothness, delivered about once a day: milliseconds of hitches per second scrolled.
final class ScrollHitchSubscriber: NSObject, MXMetricManagerSubscriber {
    static let shared = ScrollHitchSubscriber()

    func start() { MXMetricManager.shared.add(self) }

    func didReceive(_ payloads: [MXMetricPayload]) {
        guard let latest = payloads.last(where: { $0.animationMetrics != nil }),
              let ratio = latest.animationMetrics?.scrollHitchTimeRatio.value else { return }
        let start = latest.timeStampBegin
        Task { @MainActor in ScrollDiagnostics.shared.hitches(ratio, measuredSince: start) }
    }
}
#endif
