#if DEBUG
import UIKit
import SwiftUI
import QuartzCore
import ObjectiveC
import Darwin

/// Debug-only measurement for `Tests/UI/scroll-gate.sh`. `-HMScrollProbe <name>` samples the chat transcript on every
/// display frame and appends one JSON line per frame to `<dir>/<name>.jsonl`. The folder is `-HMScrollProbeOut` or
/// Documents. A line holds the UIKit offset, content size, insets, touch and deceleration state, the window and
/// content position of every row near the visible band, and every `contentOffset` write since the previous frame,
/// with who made it: `f` the finger (pan), `d` iOS deceleration, bounce or animation, `l` UIKit's own layout
/// compensation, `a` app or SwiftUI code. Nothing here runs unless the launch argument is set.
@MainActor
final class ScrollProbe {
    static let shared = ScrollProbe()
    static let name: String? = {
        let n = UserDefaults.standard.string(forKey: "HMScrollProbe") ?? ""
        return n.isEmpty || n == "NO" || n == "0" ? nil : n
    }()
    static var on: Bool { name != nil }

    private(set) weak var scrollView: UIScrollView?
    /// The chat's own finger flag and follow state, read every frame.
    var finger: () -> Bool = { false }
    var following: () -> Bool = { false }
    private var link: CADisplayLink?
    private let markers = NSHashTable<Marker>.weakObjects()
    private var writes: [String] = []
    private var notes: [String] = []
    private var buffer = ""
    private var handle: FileHandle?
    private var lines = 0
    private var seenStacks = Set<String>()
    private var lastState = 0.0
    private var started = CACurrentMediaTime()

    static var folder: URL {
        if let out = UserDefaults.standard.string(forKey: "HMScrollProbeOut"), !out.isEmpty {
            let url = URL(fileURLWithPath: out, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// Starts sampling `s`. Called when the chat finds its scroll view; a later scroll view replaces it.
    func attach(_ s: UIScrollView) {
        guard let name = Self.name else { return }
        Self.swizzleOnce()
        guard scrollView !== s else { return }
        scrollView = s
        if handle == nil {
            let url = Self.folder.appendingPathComponent(name + ".jsonl")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try? FileHandle(forWritingTo: url)
            started = CACurrentMediaTime()
            let center = NotificationCenter.default
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { ScrollProbe.shared.note("background"); ScrollProbe.shared.flush() }
            }
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { ScrollProbe.shared.note("foreground") }
            }
        }
        note("attach")
        if link == nil {
            let l = CADisplayLink(target: Ticker.shared, selector: #selector(Ticker.tick(_:)))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            l.add(to: .main, forMode: .common)
            link = l
        }
    }

    /// A scenario event (landed, background, a jump the person asked for), kept on the next frame's line.
    func note(_ text: String) {
        guard Self.on else { return }
        notes.append(text)
    }

    fileprivate func register(_ m: Marker) { markers.add(m) }

    fileprivate final class Ticker: NSObject {
        static let shared = Ticker()
        @objc func tick(_ l: CADisplayLink) { MainActor.assumeIsolated { ScrollProbe.shared.sample(l.timestamp) } }
    }

    private static func f(_ v: CGFloat) -> String { String(format: "%.2f", Double(v)) }
    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func sample(_ t: CFTimeInterval) {
        guard let s = scrollView, s.window != nil else {
            if !writes.isEmpty || !notes.isEmpty { emit(t, nil) }
            return
        }
        emit(t, s)
    }

    private func emit(_ t: CFTimeInterval, _ s: UIScrollView?) {
        var line = "{\"t\":" + String(format: "%.4f", t - started)
        if let s {
            let inset = s.adjustedContentInset
            let top = s.convert(CGPoint(x: 0, y: s.bounds.minY + inset.top), to: nil).y
            let bottom = s.convert(CGPoint(x: 0, y: s.bounds.maxY - inset.bottom), to: nil).y
            line += ",\"o\":" + Self.f(s.contentOffset.y) + ",\"c\":" + Self.f(s.contentSize.height)
                + ",\"b\":" + Self.f(s.bounds.height) + ",\"it\":" + Self.f(inset.top) + ",\"ib\":" + Self.f(inset.bottom)
                + ",\"vt\":" + Self.f(top) + ",\"vb\":" + Self.f(bottom)
                + ",\"tr\":" + (s.isTracking ? "1" : "0") + ",\"dg\":" + (s.isDragging ? "1" : "0")
                + ",\"dc\":" + (s.isDecelerating ? "1" : "0") + ",\"fd\":" + (finger() ? "1" : "0")
                + ",\"fo\":" + (following() ? "1" : "0")
            var rows: [String] = []
            for m in markers.allObjects where m.window === s.window && m.isDescendant(of: s) {
                let w = m.convert(m.bounds, to: nil)
                guard w.height > 0.5, w.maxY >= top - 500, w.minY <= bottom + 500 else { continue }
                let c = m.convert(m.bounds, to: s)
                rows.append("[\"" + Self.esc(m.rowID) + "\"," + Self.f(w.minY) + "," + Self.f(c.minY) + "," + Self.f(w.height) + "]")
            }
            line += ",\"r\":[" + rows.joined(separator: ",") + "]"
            if let list = s as? TranscriptCollectionView {
                let cells = list.visibleCells.compactMap { cell -> String? in
                    guard let c = cell as? TranscriptCell, let id = c.rowID else { return nil }
                    return "[\"" + Self.esc(id) + "\"," + Self.f(c.frame.minY) + "," + Self.f(c.safeAreaInsets.top)
                        + "," + Self.f(c.safeAreaInsets.bottom) + "]"
                }
                line += ",\"cell\":[" + cells.joined(separator: ",") + "]"
            }
        }
        if !writes.isEmpty { line += ",\"w\":[" + writes.joined(separator: ",") + "]" }
        if !notes.isEmpty { line += ",\"n\":[" + notes.map { "\"" + Self.esc($0) + "\"" }.joined(separator: ",") + "]" }
        line += "}\n"
        writes.removeAll(keepingCapacity: true)
        notes.removeAll()
        buffer += line
        lines += 1
        if lines % 12 == 0 { flush() }
        if let s, t - lastState > 0.15 { lastState = t; writeState(s) }
    }

    func flush() {
        guard !buffer.isEmpty, let handle else { return }
        handle.write(Data(buffer.utf8))
        buffer = ""
    }

    /// Where the list is, for the UI test driving it (it reads this file between gestures).
    private func writeState(_ s: UIScrollView) {
        guard let name = Self.name else { return }
        let inset = s.adjustedContentInset
        let minY = -inset.top
        let maxY = max(minY, s.contentSize.height + inset.bottom - s.bounds.height)
        let rest = !(s.isTracking || s.isDragging || s.isDecelerating || finger())
        let json = "{\"o\":\(Self.f(s.contentOffset.y)),\"min\":\(Self.f(minY)),\"max\":\(Self.f(maxY)),\"rest\":\(rest),"
            + "\"following\":\(following()),\"lines\":\(lines)}"
        try? json.write(to: Self.folder.appendingPathComponent(name + ".state.json"), atomically: true, encoding: .utf8)
    }

    // MARK: Who moved the offset

    fileprivate func recordWrite(from: CGPoint, to: CGPoint, animated: Bool) {
        let dy = to.y - from.y
        guard abs(dy) > 0.001 || animated else { return }
        let (kind, frame, stack) = Self.classify(Thread.callStackReturnAddresses)
        let source = animated ? "A" : kind
        writes.append("[\"" + source + "\"," + Self.f(from.y) + "," + Self.f(to.y) + ",\"" + Self.esc(frame) + "\"]")
        let signature = source + "|" + frame
        if !seenStacks.contains(signature), let name = Self.name {
            seenStacks.insert(signature)
            let text = "== " + signature + String(format: " t=%.3f dy=%.2f\n", CACurrentMediaTime() - started, Double(dy))
                + stack.joined(separator: "\n") + "\n\n"
            let url = Self.folder.appendingPathComponent(name + ".stacks.txt")
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close() }
            else { try? text.write(to: url, atomically: true, encoding: .utf8) }
        }
    }

    nonisolated(unsafe) private static var symbols: [UInt: String] = [:]

    private static func symbol(_ address: UInt) -> String {
        if let s = symbols[address] { return s }
        var info = Dl_info()
        var name = "?"
        if dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0 {
            let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
            let raw = info.dli_sname.map { String(cString: $0) } ?? "?"
            name = image + " " + demangle(raw)
        }
        symbols[address] = name
        return name
    }

    private typealias Demangler = @convention(c) (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?,
                                                  UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?
    private static let demangler: Demangler? = {
        guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle") else { return nil }
        return unsafeBitCast(p, to: Demangler.self)
    }()

    private static func demangle(_ raw: String) -> String {
        guard raw.hasPrefix("$s") || raw.hasPrefix("_$s"), let demangler else { return raw }
        guard let out = raw.withCString({ demangler($0, strlen($0), nil, nil, 0) }) else { return raw }
        defer { free(out) }
        return String(cString: out)
    }

    /// Finger, deceleration, UIKit layout or app, from the call stack of one offset write.
    private static func classify(_ addresses: [NSNumber]) -> (String, String, [String]) {
        let stack = addresses.prefix(40).map { symbol($0.uintValue) }
        // Drop the probe's own frames (the swizzled setter and its thunks): what is left starts at the caller.
        let own = stack.lastIndex { $0.contains("ScrollProbe") || $0.contains("assumeIsolated")
            || $0.contains("@unowned __C.CGPoint") } ?? -1
        let callers = Array(stack.dropFirst(own + 1))
        func has(_ needle: String) -> Bool { callers.contains { $0.contains(needle) } }
        let kind: String
        // A collection view's fling ticks through _smoothScroll with the pan's frames below: deceleration first.
        if has("_smoothScroll") || has("Decelerat") || has("_stopScrollingNotify") || has("_endPanNormal") { kind = "d" }
        else if has("_updatePanGesture") || has("handlePan") { kind = "f" }
        else if has("contentOffsetAdjustment") || has("_adjustContentOffsetIfNecessary")
                    || has("_updateForChangedContentSize") || has("_invalidateLayoutWithContext")
                    || has("holdAnchor") { kind = "l" }
        else { kind = "a" }
        // Who asked for this move: the first three frames above the setter.
        let caller = callers.prefix(3).map { String($0.prefix(70)) }.joined(separator: " < ")
        return (kind, caller, stack)
    }

    private static var swizzled = false
    private static func swizzleOnce() {
        guard !swizzled else { return }
        swizzled = true
        let cls: AnyClass = UIScrollView.self
        let plain = #selector(setter: UIScrollView.contentOffset)
        if let m = class_getInstanceMethod(cls, plain) {
            typealias Fn = @convention(c) (UIScrollView, Selector, CGPoint) -> Void
            let original = unsafeBitCast(method_getImplementation(m), to: Fn.self)
            let block: @convention(block) (UIScrollView, CGPoint) -> Void = { s, p in
                let before = s.contentOffset
                original(s, plain, p)
                MainActor.assumeIsolated {
                    if s === ScrollProbe.shared.scrollView { ScrollProbe.shared.recordWrite(from: before, to: s.contentOffset, animated: false) }
                }
            }
            method_setImplementation(m, imp_implementationWithBlock(block))
        }
        let animated = #selector(UIScrollView.setContentOffset(_:animated:))
        if let m = class_getInstanceMethod(cls, animated) {
            typealias Fn = @convention(c) (UIScrollView, Selector, CGPoint, Bool) -> Void
            let original = unsafeBitCast(method_getImplementation(m), to: Fn.self)
            let block: @convention(block) (UIScrollView, CGPoint, Bool) -> Void = { s, p, a in
                MainActor.assumeIsolated {
                    if a, s === ScrollProbe.shared.scrollView { ScrollProbe.shared.recordWrite(from: s.contentOffset, to: p, animated: true) }
                }
                original(s, animated, p, a)
            }
            method_setImplementation(m, imp_implementationWithBlock(block))
        }
    }

    // MARK: Row markers

    /// A view the size of one transcript row, so the probe can read where that row is on screen.
    final class Marker: UIView {
        var rowID = ""
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { MainActor.assumeIsolated { ScrollProbe.shared.register(self) } }
        }
    }

    struct MarkerView: UIViewRepresentable {
        let id: String
        func makeUIView(context: Context) -> Marker {
            let m = Marker()
            m.isUserInteractionEnabled = false
            m.isAccessibilityElement = false
            m.rowID = id
            return m
        }
        func updateUIView(_ m: Marker, context: Context) { m.rowID = id }
    }
}

extension View {
    /// Marks a transcript row for the scroll probe. Nothing is added unless `-HMScrollProbe` is set.
    @ViewBuilder func scrollProbeRow(_ id: String) -> some View {
        if ScrollProbe.on { background(ScrollProbe.MarkerView(id: id)) } else { self }
    }
}
#endif
