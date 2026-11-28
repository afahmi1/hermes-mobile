#if DEBUG
import SwiftUI
import QuartzCore

/// Scroll-performance check (debug builds only). `-HMDemo 1 -HMDemoLong 300 -HMPerfScroll 1` loads a long demo chat
/// of long Markdown replies, then scrolls it top to bottom and back, one message at a time, while a display link
/// records every frame. Results go to Documents/perf.json.
@MainActor
enum PerfHarness {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "HMPerfScroll") }

    static func run(_ proxy: ScrollViewProxy, ids: @escaping () -> [String]) async {
        let kb = UserDefaults.standard.integer(forKey: "HMDraftCost")
        if kb > 0 {
            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("draftcost.json")
            try? JSONSerialization.data(withJSONObject: oldDraftCosts(kb: kb), options: [.sortedKeys, .prettyPrinted]).write(to: url)
        }
        guard enabled else { return }
        try? await Task.sleep(for: .seconds(4))            // let the page load and settle
        let all = ids()
        guard all.count > 20 else { return }
        let meter = FrameMeter()
        meter.start()
        let started = Date()
        for pass in 0..<2 {
            let order = pass == 0 ? Array(all.reversed()) : all
            for id in order {
                proxy.scrollTo(id, anchor: .center)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        meter.stop()
        let frames = meter.deltas
        let ms = frames.map { $0 * 1000 }
        let total = Date().timeIntervalSince(started)
        let report: [String: Any] = [
            "messages": all.count, "seconds": total, "frames": frames.count,
            "avg_fps": Double(frames.count) / max(total, 0.001),
            "frames_over_33ms": ms.filter { $0 > 33.4 }.count,
            "frames_over_100ms": ms.filter { $0 > 100 }.count,
            "worst_ms": ms.max() ?? 0,
            "p95_ms": ms.sorted()[min(ms.count - 1, Int(Double(ms.count) * 0.95))],
        ]
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("perf.json")
        try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]).write(to: url)
        NSLog("HMPerf %@", report.description)
    }

    /// A long typed draft (`-HMDemoDraft <KB>`), the case that froze the phone.
    nonisolated static func draft(kb: Int) -> String {
        let line = "Need to add branching chats as a hold-menu option, and the latest button should be better designed.\n"
        return String(repeating: line, count: max(1, kb * 1024 / line.utf8.count))
    }

    /// What the composer used to do with the draft on EVERY pass of the chat screen, timed once each (ms).
    static func oldDraftCosts(kb: Int, width: CGFloat = 320) -> [String: Double] {
        let text = draft(kb: kb)
        func ms(_ work: () -> Void) -> Double { let t = CACurrentMediaTime(); work(); return (CACurrentMediaTime() - t) * 1000 }
        let view = UITextView(); view.text = text
        var out: [String: Double] = [:]
        out["1 measure whole draft (boundingRect)"] = ms {
            _ = (text as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                                options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                attributes: [.font: UIFont.preferredFont(forTextStyle: .body)], context: nil)
        }
        out["2 copy draft out of the text view to compare"] = ms { _ = view.text != text + " " }
        out["3 count characters + newlines (longDraft)"] = ms { _ = text.count > 140 || text.reduce(0) { $1 == "\n" ? $0 + 1 : $0 } >= 2 }
        out["4 trim a copy, four times (send buttons)"] = ms { for _ in 0..<4 { _ = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
        out["5 split into words (/model check)"] = ms { _ = text.split(whereSeparator: \.isWhitespace).map(String.init).first }
        out["total per pass"] = out.values.reduce(0, +)
        return out
    }

    final class FrameMeter: NSObject {
        private var link: CADisplayLink?
        private var last: CFTimeInterval = 0
        var deltas: [CFTimeInterval] = []
        func start() {
            link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link?.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
            link?.add(to: .main, forMode: .common)
        }
        func stop() { link?.invalidate(); link = nil }
        @objc func tick(_ l: CADisplayLink) {
            if last > 0 { deltas.append(l.timestamp - last) }
            last = l.timestamp
        }
    }

    /// Long Markdown replies like a real working chat: paragraphs, lists, headings, code, some very long.
    nonisolated static func longRows(_ n: Int, from t0: Double) -> [[String: Any]] {
        let para = "The bridge keeps the phone's copy until Hermes confirms it, then the transcript takes over. **Receipts** settle only on a row from after they were sent, so an earlier `ok` can't hide a new one. "
        var rows: [[String: Any]] = []
        for i in 0..<n {
            let big = i % 25 == 7
            var body = "## Step \(i)\n\n" + String(repeating: para, count: big ? 60 : 3 + i % 5)
            body += "\n\n- first point about [the queue](https://example.com)\n- second point with *emphasis*\n  - nested detail\n\n"
            if i % 4 == 0 { body += "```swift\nlet x = \(i)\nprint(x)\n```\n\n" }
            body += String(repeating: para, count: big ? 40 : 2)
            rows.append(["id": 10_000 + 2 * i, "role": "user", "content": "Question \(i): what changed in the queue?",
                         "timestamp": t0 + Double(i) * 60])
            rows.append(["id": 10_001 + 2 * i, "role": "assistant", "content": body, "timestamp": t0 + Double(i) * 60 + 30])
        }
        return rows
    }
}
#endif
