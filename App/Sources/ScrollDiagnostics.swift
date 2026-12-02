import Foundation

/// Counts how the chat list moved on a real phone, so scroll feel can be judged from evidence instead of one
/// screen recording. Nothing here holds chat text, row ids or chat names: only counts, a size histogram, the app
/// version and iOS's own scroll-hitch figure.
///
/// The report goes to the signed-in gateway (your own Mac, `POST /m/diagnostics/scroll`, bridge `diagnostics_v1`)
/// and nowhere else, only while "Share scroll diagnostics with your Mac" is on in Settings. It is on by default
/// for TestFlight and development builds and off for App Store installs. Read it on the Mac with
/// `python3 Bridge/bridge_diagnostics.py`.
///
/// What the counts mean:
/// - `gestures`: fingers put on the chat list.
/// - `moves`: scrolls the app made itself, by reason (land on the newest message, settle while rows measure,
///   snap to a streaming reply, the Latest button, restore the reader's row, reveal a row, rescue from past the end).
/// - `fights`: an app-made scroll while a finger was down or a flick was still moving. Should be 0; any is a jerk.
/// - `jumps`: the list moved more than `jumpPoints` in one step while you were reading, with no finger, no flick
///   and no app-made scroll in the previous half second. The "it jumped to the last block" symptom.
/// - `restore`: how far the reader's row had drifted when the app put it back (0-2, 2-20, 20-100, 100+ pt).
///   Large drifts are rows re-measuring above the reader; each one was a visible shift for a frame.
@MainActor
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
        var restore = [0, 0, 0, 0]
        /// iOS's ms of scroll hitches per second of scrolling (MetricKit), when it last reported one.
        var hitchRatio: Double?

        var isEmpty: Bool {
            visits == 0 && gestures == 0 && moves.isEmpty && fights == 0 && jumps == 0 && restore.allSatisfy { $0 == 0 }
                && hitchRatio == nil
        }

        mutating func merge(_ other: Report) {
            visits += other.visits
            gestures += other.gestures
            for (move, n) in other.moves { moves[move, default: 0] += n }
            fights += other.fights
            jumps += other.jumps
            restore = zip(restore, other.restore).map(+)
            hitchRatio = other.hitchRatio ?? hitchRatio
        }

        /// The JSON body the bridge stores (Bridge/bridge_diagnostics.py validates the same keys).
        func body(version: String, build: String, os: String, model: String) -> [String: Any] {
            var out: [String: Any] = ["v": 1, "version": version, "build": build, "os": os, "model": model,
                                      "visits": visits, "gestures": gestures, "fights": fights, "jumps": jumps,
                                      "restore": restore,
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

    private(set) var pending = Report()
    private(set) var lastMove = Date.distantPast
    var clock: () -> Date = Date.init

    /// Whether reports may leave the phone (Settings). Counting always happens in memory; it is tiny.
    var sharing: Bool {
        get { UserDefaults.standard.object(forKey: Self.defaultsKey) as? Bool ?? Self.onByDefault }
        set { UserDefaults.standard.set(newValue, forKey: Self.defaultsKey) }
    }

    /// TestFlight and development builds share by default; an App Store install asks first.
    static var onByDefault: Bool {
        #if DEBUG
        return true
        #else
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
        #endif
    }

    func visit() { pending.visits += 1 }
    func gesture() { pending.gestures += 1 }

    /// The app scrolled the list itself. `touching`: a finger or a flick was moving it at the time.
    func moved(_ move: Move, touching: Bool) {
        pending.moves[move, default: 0] += 1
        if touching { pending.fights += 1 }
        lastMove = clock()
    }

    /// The reader's row had drifted `drift` points when it was put back.
    func restored(drift: Double) {
        pending.restore[Self.bucket(drift)] += 1
    }

    /// One geometry step while reading. Counts a jump when nothing explains a big offset change.
    func step(offsetChange: Double, reading: Bool, touching: Bool) {
        guard reading, !touching, abs(offsetChange) > Self.jumpPoints,
              clock().timeIntervalSince(lastMove) > Self.explainWindow else { return }
        pending.jumps += 1
    }

    func hitches(_ ratio: Double) { pending.hitchRatio = ratio }

    /// Everything counted since the last report, cleared. Nil when there is nothing to say.
    func take() -> Report? {
        guard !pending.isEmpty else { return nil }
        defer { pending = Report() }
        return pending
    }

    /// A report that didn't reach the Mac goes back in, so the next one carries it.
    func putBack(_ report: Report) {
        var merged = report
        merged.merge(pending)
        pending = merged
    }
}

#if os(iOS)
import UIKit
import MetricKit

extension ScrollDiagnostics {
    /// Sends what was counted to the signed-in gateway, if sharing is on and the bridge stores reports. Called
    /// when the app leaves the foreground.
    func flush() {
        guard sharing, !DemoMode.isOn, let report = take() else { return }
        let api = API.shared
        let info = Bundle.main.infoDictionary
        let body = report.body(version: info?["CFBundleShortVersionString"] as? String ?? "?",
                               build: info?["CFBundleVersion"] as? String ?? "?",
                               os: UIDevice.current.systemVersion, model: Self.model)
        Task {
            guard let caps = try? await api.capabilities(), caps.features.contains("diagnostics_v1") else {
                return  // an older bridge: drop it rather than grow a backlog it can never take
            }
            struct Stored: Decodable { let ok: Bool }
            if (try? await api.postJSON("/m/diagnostics/scroll", body: body, as: Stored.self))?.ok != true {
                putBack(report)
            }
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
        let ratios = payloads.compactMap { $0.animationMetrics?.scrollHitchTimeRatio.value }
        guard let latest = ratios.last else { return }
        Task { @MainActor in ScrollDiagnostics.shared.hitches(latest) }
    }
}
#endif
