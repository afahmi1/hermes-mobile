import Foundation
import UniformTypeIdentifiers

/// Every file format an iPhone writes, and how each travels: its MIME, its filename extension, what kind of media it
/// is and the icon its chip shows. Apple's UTType declarations are the source (`UTType(filenameExtension:)`); this
/// only fills the gaps Apple leaves, such as CAF, which has no MIME type, and keeps the bytes' own type when a name
/// lies. Foundation only, so the format suite runs it on the Mac.
enum MediaFormats {
    enum Kind: String, Equatable { case image, video, audio, document, archive, other }

    struct Format: Equatable {
        let ext: String
        let mime: String
        let kind: Kind
        /// Where it comes from on an iPhone, for the fixture list.
        let source: String
    }

    /// Everything an iPhone produces: Camera (HEIC, HEIF, burst HEICS, JPEG, ProRAW DNG, HEVC MOV, cinematic and
    /// spatial MOV), Screenshots (PNG), screen recordings (MP4), Photos exports and downloads (TIFF, GIF, WebP, AVIF,
    /// JPEG XL, M4V), Voice Memos and the recorder (M4A), GarageBand and Files (CAF, AIFF, WAV, MP3, FLAC) and Notes
    /// or Files scans (PDF).
    static let iPhone: [Format] = [
        Format(ext: "heic", mime: "image/heic", kind: .image, source: "Camera photo"),
        Format(ext: "heif", mime: "image/heif", kind: .image, source: "Camera photo (HEIF)"),
        Format(ext: "heics", mime: "image/heic-sequence", kind: .image, source: "Burst"),
        Format(ext: "jpeg", mime: "image/jpeg", kind: .image, source: "Most Compatible camera, downloads"),
        Format(ext: "jpg", mime: "image/jpeg", kind: .image, source: "Most Compatible camera, downloads"),
        Format(ext: "png", mime: "image/png", kind: .image, source: "Screenshot"),
        Format(ext: "tiff", mime: "image/tiff", kind: .image, source: "Scans, exports"),
        Format(ext: "gif", mime: "image/gif", kind: .image, source: "Messages, Safari"),
        Format(ext: "webp", mime: "image/webp", kind: .image, source: "Safari downloads"),
        Format(ext: "avif", mime: "image/avif", kind: .image, source: "Safari downloads"),
        Format(ext: "jxl", mime: "image/jxl", kind: .image, source: "ProRAW JPEG XL, downloads"),
        Format(ext: "dng", mime: "image/x-adobe-dng", kind: .image, source: "ProRAW"),
        Format(ext: "mov", mime: "video/quicktime", kind: .video, source: "Camera video (HEVC), cinematic, spatial"),
        Format(ext: "mp4", mime: "video/mp4", kind: .video, source: "Screen recording"),
        Format(ext: "m4v", mime: "video/x-m4v", kind: .video, source: "TV app, exports"),
        Format(ext: "m4a", mime: "audio/x-m4a", kind: .audio, source: "Voice Memos, voice recorder"),
        Format(ext: "caf", mime: "audio/x-caf", kind: .audio, source: "GarageBand, apps"),
        Format(ext: "aiff", mime: "audio/aiff", kind: .audio, source: "GarageBand, Files"),
        Format(ext: "wav", mime: "audio/vnd.wave", kind: .audio, source: "Files"),
        Format(ext: "mp3", mime: "audio/mpeg", kind: .audio, source: "Files, downloads"),
        Format(ext: "flac", mime: "audio/flac", kind: .audio, source: "Files"),
        Format(ext: "pdf", mime: "application/pdf", kind: .document, source: "Document scanner, Notes, Files"),
    ]

    /// MIME types Apple declares no MIME for.
    private static let fallbackMIME: [String: String] = ["caf": "audio/x-caf", "heics": "image/heic-sequence",
                                                         "jxl": "image/jxl", "dng": "image/x-adobe-dng"]

    /// The MIME to send: the type's own, else the extension's, else a known gap, else octet-stream (the name still
    /// says what it is).
    static func mime(for type: UTType?, filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        if let m = type?.preferredMIMEType { return m }
        if let m = fallbackMIME[ext] { return m }
        if let type, let ext = type.preferredFilenameExtension, let m = fallbackMIME[ext] { return m }
        if let m = UTType(filenameExtension: ext)?.preferredMIMEType { return m }
        return "application/octet-stream"
    }

    /// The type a file name claims.
    static func type(forFilename name: String) -> UTType? {
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? nil : UTType(filenameExtension: ext)
    }

    /// A name that carries an extension for its type: "Scan" + PDF becomes "Scan.pdf". A name that already has an
    /// extension the type accepts keeps it.
    static func named(_ name: String, type: UTType) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if !ext.isEmpty, let claimed = UTType(filenameExtension: ext), claimed.conforms(to: type) || type.conforms(to: claimed) {
            return name
        }
        guard let preferred = type.preferredFilenameExtension else { return name }
        return name + "." + (preferred == "jpeg" ? "jpg" : preferred)
    }

    static func kind(mime: String, filename: String) -> Kind {
        let m = mime.lowercased()
        if m.hasPrefix("image/") { return .image }
        if m.hasPrefix("video/") { return .video }
        if m.hasPrefix("audio/") { return .audio }
        let type = UTType(mimeType: m) ?? type(forFilename: filename)
        if let type {
            if type.conforms(to: .image) { return .image }
            if type.conforms(to: .movie) { return .video }
            if type.conforms(to: .audio) { return .audio }
            if type.conforms(to: .archive) { return .archive }
            if type.conforms(to: .pdf) || type.conforms(to: .text) || type.conforms(to: .compositeContent) || type.conforms(to: .presentation)
                || type.conforms(to: .spreadsheet) { return .document }
        }
        return .other
    }

    /// The SF Symbol for a chip or sent row when there is no picture to show.
    static func icon(mime: String, filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch kind(mime: mime, filename: filename) {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .archive: return "doc.zipper"
        case .document: return ext == "pdf" ? "doc.richtext" : "doc.text"
        case .other: return "doc"
        }
    }

    /// The chip's first line: what the person attached, in words.
    static func label(mime: String, filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "heics": return "Burst photo"
        case "dng": return "RAW photo"
        case "pdf": return filename.hasPrefix("Scan ") ? "Scanned PDF" : "PDF"
        case "zip": return "Archive"
        default: break
        }
        switch kind(mime: mime, filename: filename) {
        case .image: return "Photo"
        case .video: return "Video"
        case .audio: return filename.hasPrefix("Voice ") ? "Voice recording" : "Audio"
        case .archive: return "Archive"
        case .document: return "Document"
        case .other: return "File"
        }
    }

    /// The format in the first bytes of a file, whatever its name says. Covers every iPhone format above.
    static func sniff(_ head: Data) -> UTType? {
        let b = [UInt8](head.prefix(64))
        func at(_ i: Int, _ s: String) -> Bool {
            let bytes = Array(s.utf8)
            return b.count >= i + bytes.count && Array(b[i..<(i + bytes.count)]) == bytes
        }
        if b.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return .png }
        if at(0, "GIF8") { return .gif }
        if at(0, "RIFF") && at(8, "WEBP") { return .webP }
        if at(0, "RIFF") && at(8, "WAVE") { return .wav }
        if at(0, "FORM") && (at(8, "AIFF") || at(8, "AIFC")) { return .aiff }
        if at(0, "caff") { return UTType("com.apple.coreaudio-format") }
        if at(0, "fLaC") { return UTType("org.xiph.flac") }
        if at(0, "%PDF") { return .pdf }
        if b.starts(with: [0xFF, 0x0A]) || b.starts(with: [0x00, 0x00, 0x00, 0x0C, 0x4A, 0x58, 0x4C, 0x20]) { return UTType("public.jpeg-xl") }
        if b.starts(with: [0x49, 0x49, 0x2A, 0x00]) || b.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) {
            // DNG is TIFF inside; tag 0xC612 (DNGVersion) sits in the first directory, which ImageIO reads. By
            // header alone it is TIFF, and the name decides.
            return .tiff
        }
        if at(0, "ID3") || (b.count > 1 && b[0] == 0xFF && (b[1] & 0xE0) == 0xE0) { return .mp3 }
        if at(4, "ftyp"), b.count >= 12, let brand = String(bytes: b[8..<12], encoding: .ascii) {
            switch brand {
            case "heic", "heix", "heim", "heis": return .heic
            case "hevc", "hevx", "msf1": return UTType("public.heics")
            case "mif1": return .heif
            case "avif", "avis": return UTType("public.avif")
            case "qt  ": return .quickTimeMovie
            case "M4A ", "M4B ": return UTType("com.apple.m4a-audio")
            case "M4V ", "M4VH", "M4VP": return UTType("com.apple.m4v-video")
            default: return .mpeg4Movie
            }
        }
        if at(4, "moov") || at(4, "wide") || at(4, "mdat") { return .quickTimeMovie }
        return nil
    }

    /// Reply files the inline player can't open, by extension: they get the file card (download, then Quick Look,
    /// share or save) instead of a player that only fails. Measured on the iOS 27.2 simulator: WebM and Matroska are
    /// "Cannot Open"; an .ogg's codec decides (Vorbis fails, Opus plays), so .ogg goes to the card. The bridge's
    /// Tests/test_file_media.py keeps its own list equal to this one.
    static let quickLookOnly: Set<String> = ["webm", "mkv", "ogg"]

    /// Whether a reply's audio or video file gets the inline player.
    static func playsInline(_ name: String) -> Bool {
        !quickLookOnly.contains((name as NSString).pathExtension.lowercased())
    }
}
