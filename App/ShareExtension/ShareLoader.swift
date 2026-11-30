import Foundation
import UniformTypeIdentifiers

/// Turns what another app shared (NSItemProviders) into files in a share's staging folder, plus any text or links.
/// Files are taken as the system hands them over, at their original format and full size (HEIC stays HEIC, a video
/// stays its .mov), and copied by the file system, never read into memory: an extension has about 120 MB.
enum ShareLoader {
    static let maxItems = 20

    struct Preview: Identifiable, Hashable {
        let id: Int
        let name: String
        let symbol: String
    }

    enum Kind { case file(UTType), link, text }

    /// The type to load from a provider: its first (highest fidelity) registered type that is real file data
    /// (an original HEIC before the JPEG it can also give), a folder, a link or plain text.
    static func kind(of provider: NSItemProvider) -> Kind? {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        let hasFileURL = types.contains { $0.conforms(to: .fileURL) }
        let named = !((provider.suggestedName ?? "") as NSString).pathExtension.isEmpty
        func isTextOnly(_ t: UTType) -> Bool { t.conforms(to: .plainText) || t == .text || t == .utf8PlainText }
        let fileTypes = types.filter { t in
            (t.conforms(to: .data) || t.conforms(to: .directory)) && !t.conforms(to: .url) && !t.isDynamic
                && !t.identifier.contains("thumbnail") && !t.identifier.contains(".private.")
                && (!isTextOnly(t) || hasFileURL || named)
        }
        // Photos lists its compatible JPEG before the original HEIC (or RAW): the original wins whenever it is offered.
        let compatible: Set<UTType> = [.jpeg, .png]
        if fileTypes.contains(where: { compatible.contains($0) }),
           let original = fileTypes.first(where: { $0.conforms(to: .image) && !compatible.contains($0) && $0.preferredFilenameExtension != nil }) {
            return .file(original)
        }
        if let best = fileTypes.first(where: { $0.preferredFilenameExtension != nil || $0.conforms(to: .directory) }) ?? fileTypes.first {
            return .file(best)
        }
        if types.contains(where: { $0.conforms(to: .url) }) { return .link }
        if types.contains(where: { $0.conforms(to: .text) }) { return .text }
        return nil
    }

    static func symbol(for type: UTType?) -> String {
        guard let type else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .directory) { return "folder" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .sourceCode) || type.conforms(to: .text) { return "doc.text" }
        return "doc"
    }

    /// Names and icons for the sheet, without loading anything.
    static func previews(_ providers: [NSItemProvider]) -> [Preview] {
        providers.prefix(maxItems).enumerated().compactMap { n, p in
            switch kind(of: p) {
            case .file(let type):
                let generic = type.conforms(to: .image) ? "Photo" : type.conforms(to: .movie) ? "Video"
                    : type.conforms(to: .audio) ? "Audio" : type.conforms(to: .directory) ? "Folder" : (type.localizedDescription ?? "File")
                let name = p.suggestedName.map { SharedInbox.safeName($0) } ?? generic
                return Preview(id: n, name: name, symbol: symbol(for: type))
            case .link: return Preview(id: n, name: p.suggestedName ?? "Link", symbol: "link")
            case .text: return Preview(id: n, name: "Text", symbol: "text.alignleft")
            case nil: return nil
            }
        }
    }

    /// Links and text, read before the sheet opens so they can sit in the message box (small: never a file).
    static func words(_ providers: [NSItemProvider]) async -> [String] {
        var out: [String] = []
        for p in providers.prefix(maxItems) {
            switch kind(of: p) {
            case .link:
                if let url = try? await loadObject(URL.self, from: p), !url.isFileURL { out.append(url.absoluteString) }
            case .text:
                if let text = try? await loadObject(String.self, from: p), !text.isEmpty { out.append(text) }
            default: continue
            }
        }
        return out
    }

    /// Copy every file into `files`. `progress(done, total, fraction)` runs on the main actor.
    static func load(_ providers: [NSItemProvider], into files: URL,
                     progress: @escaping @MainActor (Int, Int, Double) -> Void) async throws -> [ShareManifest.Item] {
        let picked = Array(providers.prefix(maxItems)).filter { if case .file = kind(of: $0) { return true }; return false }
        var items: [ShareManifest.Item] = []
        for (n, provider) in picked.enumerated() {
            try Task.checkCancellation()
            await progress(n, picked.count, 0)
            guard case .file(let type) = kind(of: provider) else { continue }
            let total = picked.count
            let url = try await copy(provider, type: type, into: files) { fraction in
                Task { @MainActor in progress(n, total, fraction) }
            }
            items.append(item(for: url, type: type))
            // A Live Photo: its moving half goes along as its own video file.
            if let live = provider.registeredTypeIdentifiers.first(where: { $0.contains("live-photo") }),
               let movie = try? await livePhotoMovie(provider, type: live, into: files, still: url) {
                items.append(ShareManifest.Item(file: movie.lastPathComponent, mime: SharedInbox.mime(for: movie.lastPathComponent),
                                                size: size(of: movie), kind: "live-video"))
            }
        }
        await progress(picked.count, picked.count, 1)
        return items
    }

    static func item(for url: URL, type: UTType) -> ShareManifest.Item {
        let name = url.lastPathComponent
        let kind: String
        if type.conforms(to: .directory) { kind = "folder" }
        else if type.conforms(to: .image) { kind = "photo" }
        else if type.conforms(to: .movie) || type.conforms(to: .video) { kind = "video" }
        else if type.conforms(to: .audio) { kind = "audio" }
        else { kind = "file" }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? type.preferredMIMEType ?? "application/octet-stream"
        return ShareManifest.Item(file: name, mime: mime, size: size(of: url), kind: kind)
    }

    static func size(of url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    /// The provider's name for the file, with the extension its bytes have. Photos names IMG_1234 without one.
    static func name(_ suggested: String?, loaded url: URL, type: UTType) -> String {
        let ext = url.pathExtension.isEmpty ? (type.preferredFilenameExtension ?? "") : url.pathExtension
        guard let suggested, !suggested.isEmpty else { return url.lastPathComponent }
        if (suggested as NSString).pathExtension.lowercased() == ext.lowercased() || ext.isEmpty { return suggested }
        return suggested + "." + ext
    }

    private static func copy(_ provider: NSItemProvider, type: UTType, into files: URL,
                             fraction: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let suggested = provider.suggestedName
        do {
            return try await withCheckedThrowingContinuation { (done: CheckedContinuation<URL, Error>) in
                let p = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                    // The system deletes `url` when this returns: copy now, on this thread.
                    guard let url else { return done.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
                    do {
                        let name = name(suggested, loaded: url, type: type)
                        done.resume(returning: try SharedInbox.copyItem(url, into: files, name: name))
                    } catch { done.resume(throwing: error) }
                }
                // iCloud downloads report progress here.
                Task {
                    while !p.isFinished && !p.isCancelled {
                        fraction(p.fractionCompleted)
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
            }
        } catch {
            // Some apps hand over only in-memory data (a screenshot, an edited photo). Small by nature; a movie
            // that can't come as a file is not read into memory.
            guard !type.conforms(to: .movie), !type.conforms(to: .directory) else { throw error }
            let data: Data = try await withCheckedThrowingContinuation { done in
                _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                    if let data { done.resume(returning: data) } else { done.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
                }
            }
            let ext = type.preferredFilenameExtension.map { "." + $0 } ?? ""
            let base = provider.suggestedName.map { ($0 as NSString).pathExtension.isEmpty ? $0 + ext : $0 } ?? "Shared" + ext
            let target = files.appendingPathComponent(SharedInbox.unique(SharedInbox.safeName(base), in: files))
            try data.write(to: target)
            return target
        }
    }

    /// The video of a Live Photo, taken from the bundle Photos offers alongside the still.
    private static func livePhotoMovie(_ provider: NSItemProvider, type: String, into files: URL, still: URL) async throws -> URL? {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<URL?, Error>) in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                guard let url else { return done.resume(returning: nil) }
                let fm = FileManager.default
                var found: URL?
                if let walk = fm.enumerator(at: url, includingPropertiesForKeys: nil) {
                    for case let file as URL in walk {
                        if UTType(filenameExtension: file.pathExtension)?.conforms(to: .movie) == true { found = file; break }
                    }
                } else if UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true {
                    found = url
                }
                guard let found else { return done.resume(returning: nil) }
                let stem = (still.lastPathComponent as NSString).deletingPathExtension
                do { done.resume(returning: try SharedInbox.copyItem(found, into: files, name: stem + "." + found.pathExtension)) }
                catch { done.resume(returning: nil) }
            }
        }
    }

    private static func loadObject<T: _ObjectiveCBridgeable>(_ type: T.Type, from provider: NSItemProvider) async throws -> T?
        where T._ObjectiveCType: NSItemProviderReading {
        try await withCheckedThrowingContinuation { done in
            _ = provider.loadObject(ofClass: T.self) { value, error in
                if let error { done.resume(throwing: error) } else { done.resume(returning: value) }
            }
        }
    }
}
