import ImageIO
import SwiftUI

/// Exact sizes for media in the transcript. A tile whose height depends on what the list proposes (scaledToFit in a
/// max frame, scaledToFill with only a min height) measures differently on each layout pass of the lazy stack. At the
/// bottom of a chat that re-triggers the stay-on-newest snap every time: the newest photo or video bounced up and
/// down. Every tile gets a fixed width and height from the media's shape, the same before, during and after loading.
enum MediaFit {
    /// A photo shown alone: never blown up past its real size, at most 240 wide and 220 tall, shape kept.
    static func photo(_ pixels: CGSize, maxWidth: CGFloat = 240, maxHeight: CGFloat = 220) -> CGSize {
        guard pixels.width > 0, pixels.height > 0 else { return CGSize(width: 110, height: 110) }
        let scale = min(1, maxWidth / pixels.width, maxHeight / pixels.height)
        return CGSize(width: max(44, (pixels.width * scale).rounded()), height: max(44, (pixels.height * scale).rounded()))
    }

    /// A video box from its shape: landscape fills 300 wide, portrait stands 320 tall. Unknown shape: 16:9.
    static func video(aspect: CGFloat?) -> CGSize {
        guard let a = aspect, a.isFinite, a > 0 else { return CGSize(width: 300, height: 169) }
        if a >= 1 { return CGSize(width: 300, height: max(120, (300 / a).rounded())) }
        return CGSize(width: max(140, (320 * a).rounded()), height: 320)
    }

    private static var cache: [URL: CGSize] = [:]

    /// A local image's size in pixels (EXIF orientation applied) from its header, without decoding it.
    @MainActor static func pixelSize(_ url: URL) -> CGSize? {
        if let known = cache[url] { return known }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? CGFloat, let h = props[kCGImagePropertyPixelHeight] as? CGFloat
        else { return nil }
        let orientation = props[kCGImagePropertyOrientation] as? UInt32 ?? 1
        let size = (5...8).contains(orientation) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
        cache[url] = size
        return size
    }
}

/// Horizontal scrollers inside a message (tables, code, photo rows) report when a finger is moving them, so the
/// chat's swipe-left-for-times gesture leaves them alone.
@MainActor enum SidewaysScroll {
    static var activeUntil = Date.distantPast
    static var active: Bool { Date() < activeUntil }
}

extension View {
    /// Marks a horizontal ScrollView as owning sideways swipes while it is touched or gliding.
    @ViewBuilder func ownsSidewaysSwipes() -> some View {
        if #available(iOS 18.0, *) {
            onScrollPhaseChange { _, phase in
                SidewaysScroll.activeUntil = phase == .idle ? Date().addingTimeInterval(0.25) : .distantFuture
            }
        } else {
            self
        }
    }
}
