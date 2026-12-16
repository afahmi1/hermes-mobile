#if DEBUG
import SwiftUI
import QuartzCore

/// Scroll-performance check (debug builds only). `-HMDemo 1 -HMDemoLong 300 -HMPerfScroll 1` loads a long demo chat
/// of long Markdown replies, then scrolls it top to bottom and back, one message at a time, while a display link
/// records every frame. Results go to Documents/perf.json.
@MainActor
enum PerfHarness {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "HMPerfScroll") }

    static func run(scrollTo: @escaping (String) -> Void, ids: @escaping () -> [String]) async {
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
                scrollTo(id)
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

    /// The scroll gate's long chat (`-HMDemoLong N -HMDemoMixed YES`): N turns that mix what real chats hold, so lazy
    /// row estimates are wrong in both directions. Short lines, long Markdown, code, wide tables, photos that load
    /// late (served by `DemoURLProtocol` after a delay, a 44 pt spinner until then) and tool cards. Deterministic.
    nonisolated static func mixedRows(_ n: Int, from t0: Double) -> [[String: Any]] {
        let para = "The bridge keeps the phone's copy until Hermes confirms it, then the transcript takes over. **Receipts** settle only on a row from after they were sent, so an earlier `ok` can't hide a new one. "
        let shorts = ["ok", "Thanks, go on.", "Why?", "Ship it.", "Looks right. What about the keyboard case?", "👍", "And the widget?"]
        var rows: [[String: Any]] = []
        var id = 20_000
        func add(_ row: [String: Any]) { var r = row; r["id"] = id; id += 1; rows.append(r) }
        for i in 0..<n {
            let t = t0 + Double(i) * 60
            let h = (i &* 2_654_435_761) % 1000
            add(["role": "user", "content": i % 3 == 0 ? shorts[h % shorts.count] : "Question \(i): what changed in the queue, and does it hold after a restart?", "timestamp": t])
            switch h % 9 {
            case 0:
                add(["role": "assistant", "content": "Done.", "timestamp": t + 20])
            case 1:
                var body = "## Step \(i)\n\n" + String(repeating: para, count: 2 + h % 6)
                body += "\n\n- first point about [the queue](https://example.com)\n- second point with *emphasis*\n  - nested detail\n\n"
                body += String(repeating: para, count: 1 + h % 3)
                add(["role": "assistant", "content": body, "timestamp": t + 30])
            case 2:
                let code = (0..<(6 + h % 30)).map { "let value\($0) = queue.item(\($0)).map { $0.id }" }.joined(separator: "\n")
                add(["role": "assistant", "content": "The fix, in `Queue.swift`:\n\n```swift\n" + code + "\n```\n\nThat keeps the order.", "timestamp": t + 30])
            case 3:
                let table = (0..<(4 + h % 10)).map { "| row \($0) | \($0 * 7) ms | passed after the second retry on the slow path |" }.joined(separator: "\n")
                add(["role": "assistant", "content": "Timings:\n\n| Case | Time | Notes |\n| --- | --- | --- |\n" + table + "\n\nAll within budget.", "timestamp": t + 30])
            case 4:
                let w = [1200, 800, 600, 1600][h % 4], ht = [900, 1200, 600, 700][(h / 4) % 4]
                add(["role": "assistant", "content": "Here is what the screen shows now.", "timestamp": t + 30,
                     "media": [["name": "shot-\(i).jpg", "digest": "probe-\(i)-\(w)-\(ht)", "kind": "image"]]])
            case 5:
                add(["role": "assistant", "content": "", "timestamp": t + 10, "tool_calls": [
                    ["id": "p\(i)a", "function": ["name": "read_file", "arguments": "{}"], "preview": "App/Sources/Queue.swift"],
                    ["id": "p\(i)b", "function": ["name": "terminal", "arguments": "{}"], "preview": "swift test --filter Queue"]]])
                add(["role": "tool", "tool_name": "read_file", "preview": "\(120 + h) lines", "ok": true, "timestamp": t + 12])
                add(["role": "tool", "tool_name": "terminal", "preview": "Executed \(h % 40) tests, with 0 failures", "ok": true, "timestamp": t + 18])
                add(["role": "assistant", "content": "Tests pass. " + String(repeating: para, count: 1 + h % 2), "timestamp": t + 30])
            case 6:
                add(["role": "assistant", "content": "# Long answer \(i)\n\n" + String(repeating: para + "\n\n", count: i % 50 == 6 ? 40 : 8 + h % 8), "timestamp": t + 30])
            default:
                add(["role": "assistant", "content": "Yes. " + String(repeating: para, count: 1 + h % 2), "timestamp": t + 30])
            }
        }
        return rows
    }

    /// A JPEG of the given size for the gate's late photos.
    nonisolated static func probeImage(width: Int, height: Int, seed: Int) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: width, height: height)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor(hue: CGFloat(seed % 360) / 360, saturation: 0.5, brightness: 0.8, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            UIColor.white.withAlphaComponent(0.6).setFill()
            ctx.fill(CGRect(x: size.width * 0.1, y: size.height * 0.4, width: size.width * 0.8, height: size.height * 0.2))
        }
        return image.jpegData(compressionQuality: 0.7)
    }
}

/// Row-state census for HMUIRowStateTests (`-HMRowCensus <file>`): how many times each transcript row's SwiftUI
/// state was created, and how many times each photo started to load. A rebuilt row or a photo that loads again shows
/// up as a higher count. Written as JSON a moment after each change.
enum RowCensus {
    static let path = UserDefaults.standard.string(forKey: "HMRowCensus")
    static var on: Bool { path != nil }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var born: [String: Int] = [:]
    nonisolated(unsafe) private static var loads: [String: Int] = [:]
    nonisolated(unsafe) private static var pending = false

    static func rowBorn(_ id: String) { bump { born[id, default: 0] += 1 } }
    static func imageLoad(_ digest: String) { bump { loads[digest, default: 0] += 1 } }

    private static func bump(_ change: () -> Void) {
        guard on else { return }
        let schedule: Bool = lock.withLock {
            change()
            defer { pending = true }
            return !pending
        }
        guard schedule else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            let data: Data? = lock.withLock {
                pending = false
                return try? JSONSerialization.data(withJSONObject: ["born": born, "loads": loads])
            }
            if let path, let data { try? data.write(to: URL(fileURLWithPath: path), options: .atomic) }
        }
    }

    /// Created once per row state: SwiftUI evaluates a `@StateObject`'s initial value when the storage is made and
    /// first read, so `Counter` reads it in `body`.
    final class Mark: ObservableObject {
        init(_ id: String) { RowCensus.rowBorn(id) }
    }

    struct Counter: ViewModifier {
        @StateObject private var mark: Mark
        init(id: String) { _mark = StateObject(wrappedValue: Mark(id)) }
        func body(content: Content) -> some View {
            let _ = mark
            content
        }
    }
}

extension View {
    /// Counts this row's state births for `-HMRowCensus`. Nothing is added without it.
    @ViewBuilder func rowCensus(_ id: String) -> some View {
        if RowCensus.on { modifier(RowCensus.Counter(id: id)) } else { self }
    }
}
#endif
