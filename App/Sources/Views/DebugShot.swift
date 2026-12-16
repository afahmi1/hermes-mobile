import SwiftUI
import UIKit

#if DEBUG
/// Debug captures of what the window shows (`-HMOpenChatAfter` sequences in AppModel), with the views under the middle
/// of the screen, so a device run proves whether rows drew.
@MainActor
enum DebugShot {
    /// Saves the key window as Documents/landing-<name>.jpg.
    static func window(_ name: String) {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first
        else { return }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { ctx in window.layer.render(in: ctx.cgContext) }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? image.jpegData(compressionQuality: 0.6)?.write(to: dir.appendingPathComponent("landing-\(name).jpg"))
        NSLog("HMGEO window shot %@", name)
        // What is drawn at the middle of the screen, top-most first: every view whose frame covers that point.
        let pt = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        var hits: [String] = []
        func walk(_ v: UIView, depth: Int, chainAlpha: CGFloat) {
            let a = chainAlpha * (v.isHidden ? 0 : v.alpha) * CGFloat(v.layer.opacity)
            let r = v.convert(v.bounds, to: window)
            if r.contains(pt) {
                let bg = v.backgroundColor.map { c -> String in var w: CGFloat = 0, al: CGFloat = 0; c.getWhite(&w, alpha: &al); return String(format: "bg%.2f/%.2f", w, al) } ?? "-"
                hits.append(String(format: "%@%@ a=%.2f %@ contents=%@ %@", String(repeating: ".", count: min(depth, 30)),
                                   String(describing: type(of: v)), a, NSCoder.string(for: r), v.layer.contents == nil ? "n" : "Y", bg))
            }
            for c in v.subviews { walk(c, depth: depth + 1, chainAlpha: a) }
        }
        walk(window, depth: 0, chainAlpha: 1)
        for h in hits.suffix(60) { NSLog("HMGEO hit %@", h) }
    }
    static func leafCount(_ s: UIScrollView, band: CGRect) -> Int {
        var count = 0
        func walk(_ v: UIView) {
            for c in v.subviews where !c.isHidden && c.alpha > 0.01 {
                let r = c.convert(c.bounds, to: s)
                guard r.intersects(band) else { continue }
                if c.subviews.isEmpty { count += 1 } else { walk(c) }
            }
        }
        walk(s)
        return count
    }
}
#endif
