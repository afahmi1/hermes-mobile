import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What an iPhone photo carries besides its picture: the frames of a burst (HEICS) and the depth map and portrait
/// matte of a Portrait photo. The original travels untouched; these give the agent the extra data as files it can
/// open, and a line saying what they are. Foundation and ImageIO only, so the format suite runs it on the Mac.
enum PhotoExtras {
    struct Extra: Equatable {
        /// "depth map" or "portrait matte"
        let what: String
        let png: Data
    }

    /// Frames in an image file: a burst is several, an ordinary photo one.
    static func frameCount(_ data: Data) -> Int {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
            .map(CGImageSourceGetCount) ?? 0
    }

    static func frameCount(at url: URL) -> Int {
        CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            .map(CGImageSourceGetCount) ?? 0
    }

    /// The depth (or disparity) map and the portrait effects matte inside a Portrait photo, each as a grayscale PNG.
    /// Empty for a photo without them.
    static func extras(_ data: Data) -> [Extra] {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return [] }
        var out: [Extra] = []
        let depth = [kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypeDepth]
            .lazy.compactMap { CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, $0) as? [CFString: Any] }.first
        if let depth, let png = grayscalePNG(depth) { out.append(Extra(what: "depth map", png: png)) }
        if let matte = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypePortraitEffectsMatte) as? [CFString: Any],
           let png = grayscalePNG(matte) {
            out.append(Extra(what: "portrait matte", png: png))
        }
        return out
    }

    /// The file name an extra rides under: "IMG_0042 depth map.png".
    static func name(for extra: Extra, photo: String) -> String {
        (photo as NSString).deletingPathExtension + " " + extra.what + ".png"
    }

    /// Auxiliary data is raw pixels (8-bit matte, 16- or 32-bit float depth). Each becomes an 8-bit grayscale PNG,
    /// normalised so near is light and far is dark, the way the Photos depth view shows it.
    private static func grayscalePNG(_ info: [CFString: Any]) -> Data? {
        guard let raw = info[kCGImageAuxiliaryDataInfoData] as? Data,
              let desc = info[kCGImageAuxiliaryDataInfoDataDescription] as? [String: Any],
              let width = (desc["Width"] as? NSNumber)?.intValue, let height = (desc["Height"] as? NSNumber)?.intValue,
              let row = (desc["BytesPerRow"] as? NSNumber)?.intValue, width > 0, height > 0, row > 0,
              raw.count >= row * height else { return nil }
        let bits = row / width >= 4 ? 32 : (row / width >= 2 ? 16 : 8)
        var values = [Float](repeating: 0, count: width * height)
        raw.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            for y in 0..<height {
                for x in 0..<width {
                    let at = y * row + x * (bits / 8)
                    switch bits {
                    case 32: values[y * width + x] = p.loadUnaligned(fromByteOffset: at, as: Float32.self)
                    case 16:
                        #if arch(arm64)
                        values[y * width + x] = Float(p.loadUnaligned(fromByteOffset: at, as: Float16.self))
                        #else
                        values[y * width + x] = Float(p.loadUnaligned(fromByteOffset: at, as: UInt16.self)) / 65535
                        #endif
                    default: values[y * width + x] = Float(p[at]) / 255
                    }
                }
            }
        }
        let finite = values.filter(\.isFinite)
        guard let low = finite.min(), let high = finite.max() else { return nil }
        let span = high - low > 0 ? high - low : 1
        let gray = values.map { UInt8(max(0, min(255, (($0.isFinite ? $0 : low) - low) / span * 255))) }
        guard let provider = CGDataProvider(data: Data(gray) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}
