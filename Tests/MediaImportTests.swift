import UIKit
import UniformTypeIdentifiers
import CryptoKit

@main
enum MediaImportTests {
    @MainActor static func main() async throws {
        try await checkRelayLifecycle()
        // A screenshot-sized, many-colour PNG — the shape that failed to import on-device —
        // must decode through ImageIO and land inside the 1 MiB send budget.
        let screenshot = try render(CGSize(width: 1179, height: 2556))
        precondition(screenshot.count > 2 * 1024 * 1024, "fixture is not a large image")
        let asset = try ChatMedia.image(from: screenshot)
        precondition(asset.mime == "image/jpeg")
        precondition(asset.filename.hasPrefix("Photo-"), asset.filename)
        let bytes = Data(base64Encoded: asset.base64) ?? Data()
        precondition(!bytes.isEmpty && bytes.count <= 1024 * 1024,
                     "decoded image is \(bytes.count) bytes, over budget")

        // The compressed result is a readable JPEG, not garbage bytes.
        precondition(CGImageSourceCreateWithData(bytes as CFData, nil) != nil, "attachment is not a JPEG")

        // Junk bytes are refused as unreadable, never attached.
        do { _ = try ChatMedia.image(from: Data([0x89, 0x50, 0x4E, 0x47, 0x00])); fatalError("decoded junk as an image") }
        catch ChatMedia.Failure.unreadable {}
        do { _ = try ChatMedia.image(from: Data()); fatalError("decoded empty data") }
        catch ChatMedia.Failure.unreadable {}

        let fixture = SendAttachment(mime: "image/jpeg", filename: "a.jpg", base64: "YQ==")
        let clip = SendAttachment(mime: "video/mp4", filename: "a.mp4", base64: "YWJj", clip: true)
        // A plain MP4 (a screen recording sent as a file) is not an analysis clip: it goes with anything else.
        let recording = SendAttachment(mime: "video/mp4", filename: "rec.mp4", base64: "YWJj")
        precondition(!recording.isClip && clip.isClip)
        precondition(AttachmentSelection.issue([fixture, recording, recording], fileLimit: 20, videoLimit: 20) == nil,
                     "video files travel with photos and other videos")
        precondition(AttachmentSelection.issue([fixture, fixture], fileLimit: 2, videoLimit: 3) == nil)
        precondition(AttachmentSelection.issue([fixture, fixture], fileLimit: 1, videoLimit: 3) != nil)
        precondition(AttachmentSelection.issue([clip], fileLimit: 1, videoLimit: 3) == nil)
        precondition(AttachmentSelection.issue([clip], fileLimit: 6, videoLimit: 2) != nil)
        precondition(AttachmentSelection.issue([fixture, clip], fileLimit: 20, videoLimit: 20) != nil)
        precondition(AttachmentSelection.issue(Array(repeating: fixture, count: ChatMedia.maxAttachments), fileLimit: 40, videoLimit: 40) == nil)
        precondition(AttachmentSelection.issue(Array(repeating: fixture, count: ChatMedia.maxAttachments + 1), fileLimit: 40, videoLimit: 40) != nil)

        // A HEIC original decodes through the same path (ImageIO reads it on-device).

        // Pasted-text collapse: a huge paste is isolated exactly; small edits stay inline.
        let big = String(repeating: "paste ", count: 600)  // 3,600 characters
        precondition(PasteSplit.collapse(big))
        precondition(!PasteSplit.collapse(String(repeating: "t", count: 1_999)))
        precondition(PasteSplit.collapse(String(repeating: "t", count: 2_000)))

        // Source-type sniffing names the original format; JPEGs stay unbadged.
        precondition(ChatMedia.originalTypeName(Data("GIF89a".utf8)) == "GIF")
        precondition(ChatMedia.originalTypeName(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])) == "PNG")
        precondition(ChatMedia.originalTypeName(Data([0, 0, 0, 0]) + Data("ftypheic".utf8)) == "HEIC")
        precondition(ChatMedia.originalTypeName(Data("RIFF____WEBP".utf8)) == "WebP")
        precondition(ChatMedia.originalTypeName(Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 0, count: 20)) == nil)
        precondition(ChatMedia.originalTypeName(Data()) == nil)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        let dot = renderer.image { context in
            UIColor.systemRed.setFill(); context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let gifAsset = try ChatMedia.jpeg(dot, name: "Photo", sourceType: "GIF")
        precondition((gifAsset.filename as NSString).pathExtension == "jpg" && gifAsset.sourceFormat == "GIF", gifAsset.filename)
        precondition(gifAsset.mime == "image/jpeg", "a GIF's first frame still rides as JPEG bytes")

        // A pasted image rides as a JPEG under a "Pasted image" filename, within the 1 MiB budget.
        let pasted = try ChatMedia.pasted(UIImage(data: screenshot)!)
        precondition(pasted.mime == "image/jpeg", pasted.mime)
        precondition(pasted.filename.hasPrefix("Pasted image-"), pasted.filename)
        let pastedBytes = Data(base64Encoded: pasted.base64) ?? Data()
        precondition(!pastedBytes.isEmpty && pastedBytes.count <= 1024 * 1024,
                     "pasted image is \(pastedBytes.count) bytes, over budget")
        precondition(CGImageSourceCreateWithData(pastedBytes as CFData, nil) != nil, "pasted attachment is not a JPEG")

        // A HEIC original decodes through the same path (ImageIO reads it on-device).
        if let heic = try? heicFixture(1200) {
            let h = try ChatMedia.image(from: heic)
            precondition(h.mime == "image/jpeg")
        }

        // Files passes original bytes and type through: an MP3 stays audio/mpeg, not JPEG/octet-stream.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let originalPNG = directory.appendingPathComponent("large.png")
        try screenshot.write(to: originalPNG)
        let fromFiles = try FileImport.attachment(from: originalPNG, maxBytes: 1024 * 1024)
        precondition(fromFiles.byteCount <= 1024 * 1024 && fromFiles.mime == "image/jpeg")
        precondition(fromFiles.filename == "large.jpg" && fromFiles.sourceFormat == "PNG")
        do { _ = try FileImport.attachment(from: originalPNG, maxBytes: 10); fatalError("ignored compressed image budget") }
        catch FileImport.Failure.tooLarge {}
        let audio = Data([0x49, 0x44, 0x33, 0x04, 0x00, 0x00]) + Data(repeating: 0x55, count: 1024)
        let mp3 = directory.appendingPathComponent("A song — take 2.mp3")
        try audio.write(to: mp3)
        let picked = try FileImport.attachment(from: mp3, maxBytes: 4 * 1024 * 1024)
        precondition(picked.mime == "audio/mpeg", picked.mime)
        precondition(picked.filename == "A song — take 2.mp3", picked.filename)
        precondition(Data(base64Encoded: picked.base64) == audio, "file bytes changed")
        do { _ = try FileImport.attachment(from: mp3, maxBytes: 128); fatalError("accepted oversized file") }
        catch FileImport.Failure.tooLarge {}
        let imageFile = directory.appendingPathComponent("shot.png")
        try dot.pngData()!.write(to: imageFile)
        let check0 = try FileImport.attachment(from: imageFile, maxBytes: 1024 * 1024).mime
        precondition(check0 == "image/jpeg")
        let movie = directory.appendingPathComponent("clip.mov")
        try Data([0, 0, 0, 0]).write(to: movie)
        do { _ = try FileImport.attachment(from: movie, maxBytes: 1024); fatalError("accepted a movie from Files") }
        catch FileImport.Failure.unreadable {}
        let check1 = try FileImport.safeName(URL(fileURLWithPath: "/tmp/../song.mp3"))
        precondition(check1 == "song.mp3")
        let check2 = try FileImport.safeName(URL(fileURLWithPath: "/tmp/a:b.txt"))
        precondition(check2 == "ab.txt")

        try fullResolutionPhotos()
        try originalPhotos()
        try fullSizeBatches()
        try attachmentFixes(directory)
        try iPhoneFormatsAccepted(directory)
        print("Media import decode, paste split, source types and budget boundaries passed")
    }
    /// Every iPhone format, from the real samples, through the Files/paste/drop path: accepted, the right MIME and
    /// extension, the bytes untouched (a Mac that takes originals), a sample with no extension recognised by its
    /// bytes, and pasteboard type lists choose the file (photos and videos included) over generic types.
    static func iPhoneFormatsAccepted(_ directory: URL) throws {
        guard let root = ProcessInfo.processInfo.environment["HM_FIXTURES"] else {
            print("SKIPPED iPhone formats: HM_FIXTURES not set"); return
        }
        for format in MediaFormats.iPhone {
            let sample = URL(fileURLWithPath: root).appendingPathComponent("sample." + (format.ext == "jpg" ? "jpeg" : format.ext))
            let named = directory.appendingPathComponent("IMG_0001." + format.ext)
            try? FileManager.default.removeItem(at: named)
            try FileManager.default.copyItem(at: sample, to: named)
            let a = try FileImport.attachment(from: named, maxBytes: 64 << 20, uploadMax: 2 << 30, originals: true)
            precondition(a.mime == format.mime, "\(format.ext): sent as \(a.mime)")
            precondition((a.filename as NSString).pathExtension.lowercased() == format.ext
                         || (format.ext == "heif" && a.filename.hasSuffix(".heic")),
                         "\(format.ext): named \(a.filename)")
            let sent = try Data(contentsOf: a.fileURL!), original = try Data(contentsOf: sample)
            precondition(sent == original, "\(format.ext): bytes changed")
            UploadFiles.discard([a])
            // No extension at all (a dropped or pasted item without a name): the bytes decide.
            let bare = directory.appendingPathComponent("pasted-\(format.ext)")
            try? FileManager.default.removeItem(at: bare)
            try FileManager.default.copyItem(at: sample, to: bare)
            if let b = try? FileImport.attachment(from: bare, maxBytes: 64 << 20, uploadMax: 2 << 30, originals: true) {
                precondition(!(b.filename as NSString).pathExtension.isEmpty || format.ext == "dng",
                             "\(format.ext): no extension for a bare file (\(b.filename))")
                UploadFiles.discard([b])
            }
        }
        precondition(PastedFile.type(in: ["public.data", "public.heic", "public.jpeg"]) == .heic, "paste picks the original")
        precondition(PastedFile.type(in: ["public.utf8-plain-text"]) == nil)
        precondition(PastedFile.type(in: ["com.apple.quicktime-movie"]) == .quickTimeMovie, "paste takes a video")
        precondition(PastedFile.type(in: ["com.adobe.pdf"]) == .pdf, "paste takes a PDF")
        precondition(PastedFile.type(in: ["public.folder"]) == .folder, "drop takes a folder")
        print("iPhone formats: \(MediaFormats.iPhone.count) accepted from Files, paste and drop with their original bytes")
    }

    /// A large, per-pixel-noise PNG: uncompressible, like a real photo or dense screenshot.
    /// The full-quality path: a 48 MP-class photo with a sideways orientation flag and GPS must arrive at full
    /// size, turned upright, with the location removed; fifteen of them must all fit the upload limit.
    static func fullResolutionPhotos() throws {
        let raw = try render(CGSize(width: 6048, height: 4032))
        guard let src = CGImageSourceCreateWithData(raw as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { fatalError("fixture") }
        let tagged = NSMutableData()
        let dest = CGImageDestinationCreateWithData(tagged, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, [
            kCGImagePropertyOrientation: 6,  // the iPhone portrait flag: pixels landscape, shown rotated
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 37.77, kCGImagePropertyGPSLongitude: 122.41],
            kCGImageDestinationLossyCompressionQuality: 0.95,
        ] as CFDictionary)
        precondition(CGImageDestinationFinalize(dest))
        let limit = 2 * 1024 * 1024 * 1024
        var total = 0
        for i in 0..<15 {
            let a = try ChatMedia.fullImage(from: tagged as Data, uploadMax: limit)
            precondition(a.isUpload && a.mime == "image/jpeg", "rides the upload, not inline")
            precondition(a.base64.isEmpty, "never held as base64")
            let url = a.fileURL!
            let out = CGImageSourceCreateWithURL(url as CFURL, nil)!
            let p = CGImageSourceCopyPropertiesAtIndex(out, 0, nil) as! [CFString: Any]
            let w = p[kCGImagePropertyPixelWidth] as! Int, h = p[kCGImagePropertyPixelHeight] as! Int
            precondition(w == 4032 && h == 6048, "full resolution, upright: got \(w)x\(h)")
            precondition((p[kCGImagePropertyOrientation] as? Int ?? 1) == 1, "no leftover rotation flag")
            precondition(p[kCGImagePropertyGPSDictionary] == nil, "location must not travel with the photo")
            precondition((a.size ?? 0) > 2 * 1024 * 1024, "not recompressed to a thumbnail")
            precondition(a.sha256?.count == 64)
            total += a.size ?? 0
            if i > 0 { try? FileManager.default.removeItem(at: url) }
        }
        precondition(total < limit)
        // A batch's share of the message: quality steps down first, then size. The fixture is worst-case detail,
        // so it may step down far; a real photo stays at 12 MP or more. It must fit, never be dropped.
        let budget = 8 * 1024 * 1024
        let fitted = try ChatMedia.fullImage(from: tagged as Data, uploadMax: limit, budget: budget)
        let fp = CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithURL(fitted.fileURL! as CFURL, nil)!, 0, nil) as! [CFString: Any]
        let longEdge = max(fp[kCGImagePropertyPixelWidth] as! Int, fp[kCGImagePropertyPixelHeight] as! Int)
        precondition((fitted.size ?? .max) <= budget, "fits its share of the message")
        precondition(longEdge >= 2048, "still a usable photo: got \(longEdge) px")
        do { _ = try ChatMedia.fullImage(from: tagged as Data, uploadMax: 1024); fatalError("ignored the upload limit") }
        catch ChatMedia.Failure.tooLarge {}
        print("Full-resolution photos: 15 x 24 MP upright, location stripped, \(total / 1_048_576) MB via upload")
    }

    /// A Mac that takes originals gets the HEIC itself, byte for byte; over its share it falls back to a fitted JPEG.
    static func originalPhotos() throws {
        guard let heic = try heicFixture(3024) else { print("Original photos: skipped, no HEIC encoder here"); return }
        let a = try ChatMedia.original(from: heic, uploadMax: 1 << 30, budget: 1 << 30, name: "IMG_2783.HEIC")
        precondition(a.mime == "image/heic" && a.filename == "IMG_2783.heic", "\(a.mime) \(a.filename)")
        let sent = try Data(contentsOf: a.fileURL!)
        precondition(sent == heic, "the original bytes, untouched")
        precondition(a.sourceFormat == "HEIC")
        // Over its share of the message it never sends the original anyway: it goes to the fitted-JPEG path,
        // which refuses when even that can't fit.
        do { _ = try ChatMedia.original(from: heic, uploadMax: 1 << 30, budget: 16); fatalError("sent past its share") }
        catch ChatMedia.Failure.tooLarge {}
        let png = try render(CGSize(width: 1200, height: 900))
        let p = try ChatMedia.original(from: png, uploadMax: 1 << 30, budget: 1 << 30)
        precondition(p.mime == "image/png" && p.filename.hasSuffix(".png"), "a PNG stays a PNG")
        print("Original photos: HEIC and PNG sent as themselves, over-budget falls back to a fitted JPEG")
    }

    /// A Mac that takes originals stages each uploaded photo by itself and never refuses their total, so every
    /// photo in a 20-photo batch keeps its full size: no per-photo share, no batch refusal. An older Mac still
    /// fits photos to Hermes's per-message cap.
    static func fullSizeBatches() throws {
        let gb2 = 2 * 1024 * 1024 * 1024, mb128 = 128 * 1024 * 1024
        // 20 photos: the old share was 128 MB * 0.9 / 20, about 5.8 MB each, so a 48 MP shot or ProRAW was shrunk.
        precondition(ChatMedia.photoBudget(uploadMax: gb2, messageMax: mb128, inDraft: 0, share: 20, originals: true) == gb2,
                     "originals: each photo gets the whole upload limit")
        precondition(ChatMedia.photoBudget(uploadMax: gb2, messageMax: mb128, inDraft: 100 * 1024 * 1024, share: 20,
                                           originals: true) == gb2, "photos already in the draft don't shrink the next")
        let old = ChatMedia.photoBudget(uploadMax: gb2, messageMax: mb128, inDraft: 0, share: 20, originals: false)
        precondition(old == mb128 * 9 / 10 / 20, "an older Mac keeps the shared budget")
        precondition(ChatMedia.photoBudget(uploadMax: nil, messageMax: mb128, inDraft: 0, share: 1, originals: true) == mb128 * 9 / 10,
                     "no resumable uploads: originals can't apply")
        precondition(ChatMedia.photoBudget(uploadMax: gb2, messageMax: mb128, inDraft: mb128, share: 4, originals: false) == 2 * 1024 * 1024,
                     "the shared budget never drops under 2 MB")

        // Twenty 40 MB uploaded originals (800 MB) pass on a Mac that takes originals, and are refused on one that doesn't.
        var big: [SendAttachment] = []
        for i in 0..<20 {
            var a = SendAttachment(mime: "image/heic", filename: "IMG_\(i).heic", base64: "")
            a.localFile = "IMG_\(i).heic"; a.size = 40 * 1024 * 1024
            big.append(a)
        }
        precondition(AttachmentSelection.issue(big, fileLimit: 4 << 20, videoLimit: 4 << 20, uploadLimit: gb2,
                                               messageLimit: mb128, originals: true) == nil,
                     "originals: 800 MB of uploaded photos is one message")
        precondition(AttachmentSelection.issue(big, fileLimit: 4 << 20, videoLimit: 4 << 20, uploadLimit: gb2,
                                               messageLimit: mb128) != nil, "an older Mac still refuses past its cap")
        print("Full-size batches: 20 originals keep their size on a Mac that takes originals; older Macs share the cap")
    }

    /// Limits, names, real types, huge photos, thumbnails from files, and packages from Files.
    static func attachmentFixes(_ directory: URL) throws {
        // Hermes's 128 MB per-message cap is for photos only; a 200 MB PDF is limited by the upload cap alone.
        func upload(_ mime: String, _ size: Int) -> SendAttachment {
            SendAttachment(mime: mime, filename: "f", base64: "", localFile: UUID().uuidString, sha256: "0", size: size)
        }
        let mb = 1024 * 1024
        precondition(AttachmentSelection.issue([upload("application/pdf", 200 * mb), upload("application/zip", 300 * mb)],
                                               fileLimit: 50 * mb, videoLimit: 50 * mb, uploadLimit: 2048 * mb, messageLimit: 128 * mb) == nil,
                     "a big document was held to the photo cap")
        precondition(AttachmentSelection.issue([upload("image/heic", 70 * mb), upload("image/png", 70 * mb)],
                                               fileLimit: 50 * mb, videoLimit: 50 * mb, uploadLimit: 2048 * mb, messageLimit: 128 * mb) != nil,
                     "photos over the per-message cap were let through")
        precondition(AttachmentSelection.issue([upload("application/pdf", 3000 * mb)],
                                               fileLimit: 50 * mb, videoLimit: 50 * mb, uploadLimit: 2048 * mb, messageLimit: 128 * mb) != nil)

        // Names: macOS screenshot spaces become plain spaces, the name is NFC, and a long name keeps its extension.
        let screenshot = try FileImport.safeName("Screenshot 2026-11-27 at 9.41.07\u{202F}PM.png")
        precondition(screenshot == "Screenshot 2026-11-27 at 9.41.07 PM.png", screenshot)
        let spaced = try FileImport.safeName("a\u{00A0}b\u{2009}c.txt")
        precondition(spaced == "a b c.txt", spaced)
        let nfc = try FileImport.safeName("Cafe\u{0301}.txt")
        precondition(Array(nfc.unicodeScalars) == Array("Caf\u{00E9}.txt".unicodeScalars), "not NFC")
        let long = try FileImport.safeName(String(repeating: "quarterly report ", count: 20) + "final.pdf")
        precondition(long.unicodeScalars.count <= 120 && long.hasSuffix(".pdf"), long)
        let emoji = try FileImport.safeName(String(repeating: "👍🏽", count: 90) + ".txt")
        precondition(emoji.unicodeScalars.count <= 120 && emoji.hasSuffix(".txt"), "\(emoji.unicodeScalars.count)")
        precondition(emoji.dropLast(4).allSatisfy { $0 == "👍🏽" }, "cut through a character")
        let bare = try FileImport.safeName(String(repeating: "x", count: 300))
        precondition(bare.unicodeScalars.count == 120)

        // The bytes decide an image's type: TIFF saved as .jpg goes as TIFF, named .tiff, never labelled JPEG.
        let tiffData = NSMutableData()
        let tiffDest = CGImageDestinationCreateWithData(tiffData, UTType.tiff.identifier as CFString, 1, nil)!
        let small = try render(CGSize(width: 64, height: 48))
        let smallImage = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(small as CFData, nil)!, 0, nil)!
        CGImageDestinationAddImage(tiffDest, smallImage, nil)
        precondition(CGImageDestinationFinalize(tiffDest))
        let liar = directory.appendingPathComponent("IMG_0042.jpg")
        try (tiffData as Data).write(to: liar)
        let honest = try FileImport.attachment(from: liar, maxBytes: 1 << 20, uploadMax: 1 << 30, originals: true)
        precondition(honest.mime == "image/tiff" && honest.filename == "IMG_0042.tiff", "\(honest.mime) \(honest.filename)")
        let tiffOriginal = try ChatMedia.original(from: tiffData as Data, uploadMax: 1 << 30, budget: 1 << 30)
        precondition(tiffOriginal.mime == "image/tiff" && tiffOriginal.filename.hasSuffix(".tiff") && tiffOriginal.sourceFormat == "TIFF",
                     "\(tiffOriginal.mime) \(tiffOriginal.filename)")
        if let heic = try heicFixture(256) {
            let fake = directory.appendingPathComponent("Holiday.jpg")
            try heic.write(to: fake)
            let real = try FileImport.attachment(from: fake, maxBytes: 1 << 20, uploadMax: 1 << 30, originals: true)
            precondition(real.mime == "image/heic" && real.filename == "Holiday.heic", "\(real.mime) \(real.filename)")
        }

        // Uploaded photos have a picture for the chip and the preview, read from the file.
        guard let thumb = ChatMedia.previewImage(tiffOriginal, pixels: 32) else { fatalError("no thumbnail for an uploaded photo") }
        precondition(max(thumb.size.width, thumb.size.height) <= 32)
        precondition(ChatMedia.previewImage(SendAttachment(mime: "image/png", filename: "a.png", base64: "", localFile: "missing.png"), pixels: 32) == nil)

        // A photo over the bridge's 50 MP never goes as its original: it becomes a fitted JPEG under 50 MP.
        let side = 7_200
        let gray = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        gray.setFillColor(gray: 0.5, alpha: 1)
        gray.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let hugeData = NSMutableData()
        let hugeDest = CGImageDestinationCreateWithData(hugeData, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(hugeDest, gray.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(hugeDest))
        let fitted = try ChatMedia.original(from: hugeData as Data, uploadMax: 1 << 30, budget: 1 << 30)
        let fp = CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithURL(fitted.fileURL! as CFURL, nil)!, 0, nil) as! [CFString: Any]
        let pixels = (fp[kCGImagePropertyPixelWidth] as! Int) * (fp[kCGImagePropertyPixelHeight] as! Int)
        precondition(fitted.mime == "image/jpeg" && pixels <= ChatMedia.maxPixels && pixels > 40_000_000, "\(fitted.mime) \(pixels)")
        try? FileManager.default.removeItem(at: fitted.fileURL!)

        // A package (an .rtfd, a Pages document) is a folder: Files hands it over zipped, named so.
        let package = directory.appendingPathComponent("Notes.rtfd", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("{\\rtf1 hello}".utf8).write(to: package.appendingPathComponent("TXT.rtf"))
        let zipped = try FileImport.coordinated(package) { local, filename, zipped in
            (try FileImport.attachment(from: local, filename: filename, maxBytes: 1 << 20), zipped)
        }
        precondition(zipped.1 && zipped.0.filename == "Notes.rtfd.zip" && zipped.0.mime == "application/zip",
                     "\(zipped.0.filename) \(zipped.0.mime)")
        precondition(Data(base64Encoded: zipped.0.base64)?.starts(with: [0x50, 0x4B]) == true, "not a zip")
        // A plain file goes through the coordinator unchanged.
        let plain = try FileImport.coordinated(liar) { local, filename, zipped in (filename, zipped, try Data(contentsOf: local)) }
        precondition(plain.0 == "IMG_0042.jpg" && !plain.1 && plain.2 == tiffData as Data)

        // A copied PDF on the pasteboard is a file, and so is a picture (read as its own file so a HEIC stays HEIC);
        // text never is. (A pasteboard that also holds text pastes the text: the composer checks that first.)
        precondition(PastedFile.type(in: ["com.adobe.pdf"]) == .pdf)
        precondition(PastedFile.type(in: ["public.utf8-plain-text", "public.png"]) == .png)
        precondition(PastedFile.type(in: ["public.utf8-plain-text", "public.png"], images: false) == nil)
        precondition(PastedFile.type(in: ["dyn.ah62d4rv4gu8y", "public.url"]) == nil)
        print("Attachment fixes: photo-only message cap, names, real image types, 50 MP fallback, file thumbnails, packages, pasted files")
    }

    static func render(_ size: CGSize) throws -> Data {
        let w = Int(size.width), h = Int(size.height)
        var noise = Data(capacity: w * h * 4)
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        for _ in 0..<(w * h) {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            noise.append(UInt8(truncatingIfNeeded: seed >> 16))
            noise.append(UInt8(truncatingIfNeeded: seed >> 40))
            noise.append(UInt8(truncatingIfNeeded: seed >> 8))
            noise.append(0xFF)
        }
        guard let provider = CGDataProvider(data: noise as CFData) else { throw ChatMedia.Failure.unreadable }
        let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                         space: CGColorSpaceCreateDeviceRGB(),
                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        guard let cg, let png = UIImage(cgImage: cg).pngData() else { throw ChatMedia.Failure.unreadable }
        return png
    }

    /// A small solid-colour HEIC, or nil when the platform cannot encode HEIC (older simulator).
    static func heicFixture(_ pixels: Int) throws -> Data? {
        // Scale 1, so `pixels` is the real pixel size: at the screen's 3x a "3024" fixture would be 82 MP,
        // over the bridge's 50 MP, and rightly sent as a fitted JPEG instead of the original.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: pixels, height: pixels), format: format)
        let image = renderer.image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(origin: .zero, size: CGSize(width: pixels, height: pixels)))
        }
        guard let cg = image.cgImage else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.heic.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    @MainActor private static func checkRelayLifecycle() async throws {
        func encoded(_ fields: [String: String]) throws -> String {
            try JSONEncoder().encode(fields).base64EncodedString()
        }

        let defaults = UserDefaults.standard
        let oldSample = defaults.object(forKey: DemoMode.sampleKey)
        defaults.set(false, forKey: DemoMode.sampleKey)
        defer {
            defaults.set(oldSample, forKey: DemoMode.sampleKey)
            API.activate(nil)
        }
        let login = GatewayLogin(server: URL(string: "http://127.0.0.1:1")!, token: "relay-fixture")
        API.activate(login)
        let account = API.accountID(for: login)
        let entry = "push.relay." + account
        let queue = "push.relay.revocations"
        let token = "test-apns-token"
        let id = SHA256.hash(data: Data(("sandbox/" + token).utf8)).map { String(format: "%02x", $0) }.joined()
        var storage = [entry: try encoded(["id": id, "send": "send-fixture", "revoke": "revoke-fixture"])]
        var writable = true
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RelayAuditProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let relay = RelayRegistration(host: URL(string: "https://relay.example.invalid"), session: session,
                                      read: { storage[$0] }, write: {
                                          guard writable else { return false }
                                          storage[$0] = $1
                                          return true
                                      }, delete: { storage.removeValue(forKey: $0); return true },
                                      loadKey: { Curve25519.KeyAgreement.PrivateKey() }, registrationChanged: {})
        let api = API.shared
        let unavailable = await relay.checkSupport(for: api) { throw URLError(.notConnectedToInternet) }
        precondition(!unavailable && RelayAuditProtocol.paths.isEmpty,
                     "an offline launch must wait before replacing a gateway's relay registration")
        relay.reset()
        let available = await relay.checkSupport(for: api) {
            try JSONDecoder().decode(BridgeCapabilities.self, from:
                Data(#"{"features":["push_relay_v1"],"device_id":"test","manage_devices":false}"#.utf8))
        }
        precondition(available && relay.needsRegistration(account),
                     "a successful capability read enables relay registration without signing in again")
        relay.configure(account, supported: true)
        storage[queue] = try encoded(["old-revoke": "old-device"])
        defaults.set(true, forKey: DemoMode.sampleKey)
        precondition(!relay.needsRegistration(account) && relay.drainRevocations() == nil)
        let sampleRegistration = await relay.registration(account: account, token: token, environment: "sandbox")
        precondition(sampleRegistration == nil && RelayAuditProtocol.paths.isEmpty,
                     "registering and draining real relay credentials must stay offline in Sample Mode")
        defaults.set(false, forKey: DemoMode.sampleKey)
        await relay.drainRevocations()?.value
        precondition(RelayAuditProtocol.paths == ["/revoke"])
        let retry = await relay.registration(account: account, token: token, environment: "sandbox")
        precondition(retry?["send"] == "send-fixture" && RelayAuditProtocol.paths.last == "/verify",
                     "a relay timeout must not remove an existing registration")
        writable = false
        relay.signOut(account)
        await relay.drainRevocations()?.value
        precondition(storage[entry] == nil && RelayAuditProtocol.paths == ["/revoke", "/verify", "/revoke"],
                     "sign-out still revokes in this launch when Keychain cannot save the retry queue")
        print("Relay sample isolation, verification failure and sign-out revocation passed")
    }
}

private final class RelayAuditProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requested: [String] = []
    static var paths: [String] { lock.withLock { requested } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { preconditionFailure("missing fixture URL") }
        Self.lock.withLock { Self.requested.append(url.path) }
        let status = url.path == "/verify" ? 503 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
