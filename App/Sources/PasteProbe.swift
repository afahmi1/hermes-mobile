#if DEBUG
import SwiftUI
import QuartzCore

/// Huge-paste timing (debug builds only).
///
/// - `-HMDemoPaste <lines>` seeds the open chat's composer with one pasted chunk of that many realistic lines.
/// - `-HMOpenPasteAfter <ms>` opens that chunk's sheet N ms after the chip appears, like a tap.
/// - `-HMPasteEditAfter <ms>` (read-first sheet) taps Edit N ms after the sheet appears.
/// - `-HMPasteIngest <lines>` runs the paste-ingest path (threshold check + absorbPaste) on a text that size.
/// - `-HMPasteTypeAfter <ms>` (after the tap) types five characters into the focused text view, one per frame.
/// - `-HMPasteCloseAfter <ms>` (after the tap) presses Done.
///
/// A display link watches the main thread from launch and logs every frame gap over 50 ms as `HMSTALL <ms>`.
/// Twelve seconds after the tap, every mark and stall goes to Documents/paste-probe.json and to the log as `HMPASTE`.
@MainActor
enum PasteProbe {
    static var seedLines: Int { UserDefaults.standard.integer(forKey: "HMDemoPaste") }
    static var openAfter: Int { UserDefaults.standard.integer(forKey: "HMOpenPasteAfter") }
    static var editAfter: Int { UserDefaults.standard.integer(forKey: "HMPasteEditAfter") }
    static var ingestLines: Int { UserDefaults.standard.integer(forKey: "HMPasteIngest") }
    static var typeAfter: Int { UserDefaults.standard.integer(forKey: "HMPasteTypeAfter") }
    static var closeAfter: Int { UserDefaults.standard.integer(forKey: "HMPasteCloseAfter") }
    static var active: Bool { seedLines > 0 || ingestLines > 0 }
    /// Posted when the probe presses Done (the sheet listens in debug builds).
    static let close = Notification.Name("HMPasteProbeClose")

    private static var monitor: Monitor?
    private static var t0: CFTimeInterval?
    private static var marks: [(String, Double)] = []
    private static var reported = false

    /// Realistic pasted lines: a mix of log output, code and prose, about 70 bytes each.
    nonisolated static func text(lines: Int) -> String {
        let samples = [
            "2026-11-29T14:24:50.123Z INFO  bridge: POST /m/chat/default/turn 200 in 41 ms (queue depth 0)",
            "    func persist(_ part: ComposerDisk.Part) { guard let account = composerAccount else { return } }",
            "The draft stays on the phone until the Mac confirms it; then the transcript takes over.",
            "| step | file | result |",
            "  - retry with backoff: 5 s, 10 s, 20 s, capped at two minutes",
            "error: cannot find 'PasteChip' in scope (ChatView.swift:1603:8)",
            "let lines = text.utf8.reduce(0) { $1 == 10 ? $0 + 1 : $0 }  // count newlines once",
            "",
        ]
        var out = ""
        out.reserveCapacity(lines * 72)
        for i in 0..<max(1, lines) {
            out += "\(i + 1): " + samples[i % samples.count] + "\n"
        }
        return out
    }

    static func startMonitor() {
        guard active, monitor == nil else { return }
        monitor = Monitor()
        monitor?.start()
    }

    /// The chip was tapped (or the launch flag stood in for a tap): the clock starts here.
    static func tap() {
        t0 = CACurrentMediaTime()
        marks = []
        reported = false
        monitor?.stalls = []
        mark("tap")
        Task { @MainActor in
            if typeAfter > 0 {
                try? await Task.sleep(for: .milliseconds(typeAfter))
                await typeFive()
            }
        }
        Task { @MainActor in
            if closeAfter > 0 {
                try? await Task.sleep(for: .milliseconds(closeAfter))
                mark("close")
                NotificationCenter.default.post(name: close, object: nil)
                markNextFrame("close first frame")
            }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(12, Double(max(typeAfter, closeAfter)) / 1000 + 5)))
            report()
        }
    }

    /// Types like a person would: one character, then wait for the frame that shows it.
    private static func typeFive() async {
        guard let view = firstResponderTextView() else { mark("type: no focused text view"); return }
        for i in 1...5 {
            let start = CACurrentMediaTime()
            view.insertText("x")
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                monitor?.onNextFrame { done.resume() } ?? done.resume()
            }
            let ms = (CACurrentMediaTime() - start) * 1000
            marks.append(("keystroke \(i) to frame", ms))
            NSLog("HMPASTE keystroke %d %.1f ms", i, ms)
        }
    }

    private static func firstResponderTextView() -> UITextView? {
        func find(_ v: UIView) -> UITextView? {
            if let t = v as? UITextView, t.isFirstResponder { return t }
            for s in v.subviews { if let t = find(s) { return t } }
            return nil
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for w in scene.windows { if let t = find(w) { return t } }
        }
        return nil
    }

    static func mark(_ name: String) {
        guard let t0 else { return }
        let ms = (CACurrentMediaTime() - t0) * 1000
        marks.append((name, ms))
        NSLog("HMPASTE mark %@ %.1f ms", name, ms)
    }

    /// The first frame drawn after `name`: marks when the screen actually showed it.
    static func markNextFrame(_ name: String) {
        monitor?.onNextFrame { mark(name) }
    }

    /// Times one synchronous piece of work (ingest steps).
    static func time(_ name: String, _ work: () -> Void) {
        let start = CACurrentMediaTime()
        work()
        let ms = (CACurrentMediaTime() - start) * 1000
        marks.append((name + " (duration)", ms))
        NSLog("HMPASTE time %@ %.1f ms", name, ms)
    }

    static func report() {
        guard !reported else { return }
        reported = true
        let stalls = monitor?.stalls ?? []
        var out: [String: Any] = [
            "marks": marks.map { ["name": $0.0, "ms": ($0.1 * 10).rounded() / 10] },
            "stalls_over_50ms": stalls.map { ["at_ms": ($0.at * 10).rounded() / 10, "ms": ($0.ms * 10).rounded() / 10] },
            "max_stall_ms": ((stalls.map(\.ms).max() ?? 0) * 10).rounded() / 10,
            "seed_lines": seedLines, "ingest_lines": ingestLines,
        ]
        if let visible = marks.first(where: { $0.0 == "sheet first frame" }) { out["tap_to_sheet_frame_ms"] = visible.1 }
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("paste-probe.json")
        try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .prettyPrinted]).write(to: url)
        NSLog("HMPASTE report %@", out.description)
    }

    /// Frame gaps on the main thread. A gap is time the run loop could not draw: a stall.
    @MainActor final class Monitor: NSObject {
        private var link: CADisplayLink?
        private var last: CFTimeInterval = 0
        private var pending: [() -> Void] = []
        var stalls: [(at: Double, ms: Double)] = []

        func start() {
            link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link?.add(to: .main, forMode: .common)
        }

        func onNextFrame(_ action: @escaping () -> Void) { pending.append(action) }

        @objc private func tick(_ link: CADisplayLink) {
            let now = CACurrentMediaTime()
            if last > 0 {
                let gap = (now - last) * 1000
                if gap > 50 {
                    let at = PasteProbe.t0.map { (last - $0) * 1000 } ?? -1
                    stalls.append((at, gap))
                    NSLog("HMSTALL %.0f ms (starting %.0f ms after tap)", gap, at)
                }
            }
            last = now
            let run = pending
            pending = []
            run.forEach { $0() }
        }
    }
}
#endif
