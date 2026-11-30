import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Every format an iPhone writes, from a real sample in Tests/fixtures/iphone (made by make-iphone-fixtures.swift
/// and ffmpeg/afconvert/cjxl), gets the right MIME and extension, is recognised from its bytes, has a label and an
/// icon, and photos keep their extras (burst frames, Portrait depth and matte).
@main struct IPhoneFormatsTests {
    static func main() throws {
        let folder = URL(fileURLWithPath: "Tests/fixtures/iphone")
        let expected: [String: (mime: String, kind: MediaFormats.Kind, label: String)] = [
            "heic": ("image/heic", .image, "Photo"), "heif": ("image/heif", .image, "Photo"),
            "heics": ("image/heic-sequence", .image, "Burst photo"), "jpeg": ("image/jpeg", .image, "Photo"),
            "jpg": ("image/jpeg", .image, "Photo"), "png": ("image/png", .image, "Photo"),
            "tiff": ("image/tiff", .image, "Photo"), "gif": ("image/gif", .image, "Photo"),
            "webp": ("image/webp", .image, "Photo"), "avif": ("image/avif", .image, "Photo"),
            "jxl": ("image/jxl", .image, "Photo"), "dng": ("image/x-adobe-dng", .image, "RAW photo"),
            "mov": ("video/quicktime", .video, "Video"), "mp4": ("video/mp4", .video, "Video"),
            "m4v": ("video/x-m4v", .video, "Video"), "m4a": ("audio/x-m4a", .audio, "Audio"),
            "caf": ("audio/x-caf", .audio, "Audio"), "aiff": ("audio/aiff", .audio, "Audio"),
            "wav": ("audio/vnd.wave", .audio, "Audio"), "mp3": ("audio/mpeg", .audio, "Audio"),
            "flac": ("audio/flac", .audio, "Audio"), "pdf": ("application/pdf", .document, "PDF")]
        // The list covers exactly the formats Zayd named, nothing silently missing.
        precondition(Set(MediaFormats.iPhone.map(\.ext)) == Set(expected.keys),
                     "format list differs: \(Set(MediaFormats.iPhone.map(\.ext)).symmetricDifference(expected.keys))")
        for format in MediaFormats.iPhone {
            let want = expected[format.ext]!
            let name = "IMG_0001." + format.ext
            let type = UTType(filenameExtension: format.ext)
            precondition(type != nil, "\(format.ext): Apple declares no type")
            precondition(format.mime == want.mime, "\(format.ext): table says \(format.mime)")
            // What a picked or pasted file gets: Apple's own declaration, gaps filled.
            let mime = MediaFormats.mime(for: type, filename: name)
            precondition(mime == want.mime, "\(format.ext): sent as \(mime), want \(want.mime)")
            precondition(mime != "application/octet-stream", "\(format.ext): no MIME")
            precondition(MediaFormats.kind(mime: mime, filename: name) == want.kind, "\(format.ext): wrong kind")
            precondition(MediaFormats.label(mime: mime, filename: name) == want.label,
                         "\(format.ext): labelled \(MediaFormats.label(mime: mime, filename: name))")
            precondition(MediaFormats.icon(mime: mime, filename: name) != "doc", "\(format.ext): generic icon")
            // A name without an extension gets the right one; one with a fitting extension keeps it.
            let named = MediaFormats.named("Pasted", type: type!)
            precondition(!(named as NSString).pathExtension.isEmpty, "\(format.ext): no extension added")
            precondition(MediaFormats.named(name, type: type!) == name, "\(format.ext): renamed a correct name")

            // The real sample: recognised from its bytes, and images open in ImageIO with their pixels.
            let sample = folder.appendingPathComponent("sample." + (format.ext == "jpg" ? "jpeg" : format.ext))
            let data = try Data(contentsOf: sample)
            precondition(!data.isEmpty, "\(sample.lastPathComponent) missing")
            guard let sniffed = MediaFormats.sniff(data) else { fatalError("\(format.ext): bytes not recognised") }
            let fits = sniffed.conforms(to: type!) || type!.conforms(to: sniffed)
                || (format.ext == "heif" && sniffed == .heic)           // an iPhone .heif is the HEIC container
                || (format.ext == "dng" && sniffed == .tiff)            // DNG is TIFF inside; the name decides
            precondition(fits, "\(format.ext): bytes read as \(sniffed.identifier)")
            if want.kind == .image, format.ext != "dng" {
                let source = CGImageSourceCreateWithData(data as CFData, nil)
                precondition(source.map(CGImageSourceGetCount) ?? 0 > 0, "\(format.ext): ImageIO can't open the sample")
            }
        }

        // Burst: one file, three frames, counted.
        let burst = try Data(contentsOf: folder.appendingPathComponent("sample.heics"))
        precondition(PhotoExtras.frameCount(burst) == 3, "burst frames: \(PhotoExtras.frameCount(burst))")
        precondition(PhotoExtras.extras(burst).isEmpty)
        // Portrait: the depth map and matte come out as PNGs named after the photo; plain photos have none.
        let portrait = try Data(contentsOf: folder.appendingPathComponent("sample-portrait.heic"))
        let extras = PhotoExtras.extras(portrait)
        precondition(extras.map(\.what) == ["depth map", "portrait matte"], "portrait extras: \(extras.map(\.what))")
        for extra in extras {
            precondition(MediaFormats.sniff(extra.png) == .png, "\(extra.what) is not a PNG")
            let source = CGImageSourceCreateWithData(extra.png as CFData, nil)!
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
            precondition((props[kCGImagePropertyPixelWidth] as? Int) == 16, "\(extra.what) lost its size")
        }
        precondition(PhotoExtras.name(for: extras[0], photo: "IMG_0042.HEIC") == "IMG_0042 depth map.png")
        let plain = try Data(contentsOf: folder.appendingPathComponent("sample.heic"))
        precondition(PhotoExtras.extras(plain).isEmpty)
        // A spatial-style recording (two video tracks) is still just a QuickTime movie to the phone.
        let spatial = try Data(contentsOf: folder.appendingPathComponent("sample-spatial.mov"))
        precondition(MediaFormats.sniff(spatial) == .quickTimeMovie)
        // Sent previews: a video keeps a poster frame and a PDF its first page, beside the photos.
        let send = "fmt-" + UUID().uuidString
        let mov = try UploadFiles.adopt(folder.appendingPathComponent("sample.mov"), filename: "Video.mov", mime: "video/quicktime", move: false)
        let pdf = try UploadFiles.adopt(folder.appendingPathComponent("sample.pdf"), filename: "Scan 1.pdf", mime: "application/pdf", move: false)
        let png = SendAttachment(mime: "image/png", filename: "a.png",
                                 base64: try Data(contentsOf: folder.appendingPathComponent("sample.png")).base64EncodedString())
        let m4a = SendAttachment(mime: "audio/x-m4a", filename: "Voice.m4a",
                                 base64: try Data(contentsOf: folder.appendingPathComponent("sample.m4a")).base64EncodedString())
        let kept = SentPreviews.make(send: send, session: "s", text: "look", attachments: [png, mov, pdf, m4a])
        precondition(kept.map(SentPreviews.shown) == [.photo, .video, .page], "sent previews: \(kept.map(\.lastPathComponent))")
        UploadFiles.discard([mov, pdf])
        print("IPhoneFormats: \(MediaFormats.iPhone.count) formats checked against real samples")
    }
}
