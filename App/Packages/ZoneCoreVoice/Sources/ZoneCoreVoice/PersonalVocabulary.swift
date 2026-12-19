// by zayd/cold @ zayd.wtf
// Vendored from Zone (MIT) with changes; see App/Packages/ZoneCoreVoice/VENDORED.md.

import Foundation

/// Local, case-preserving ASR vocabulary shared by the app and keyboard. No replacement rules.
public final class PersonalVocabulary: @unchecked Sendable {
    public struct Document: Codable, Equatable, Sendable {
        public var version: Int = 1
        public var words: [String]
        public var learnsFromCorrections: Bool = true
        private enum CodingKeys: String, CodingKey { case version, words, learnsFromCorrections }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decode(Int.self, forKey: .version)
            words = try c.decode([String].self, forKey: .words)
            learnsFromCorrections = try c.decodeIfPresent(Bool.self, forKey: .learnsFromCorrections) ?? true
        }
        public init(words: [String]) { self.words = words }
    }
    public enum StoreError: Error { case unsupportedVersion, coordinationFailed }
    public let fileURL: URL
    private let lock = NSLock()

    // Vendored change: Zone's `shared` store lives in Zone's App Group. Prometheus passes its own file.

    public init(fileURL: URL) { self.fileURL = fileURL }

    public func words() throws -> [String] { try document().words }

    public func document() throws -> Document {
        lock.lock(); defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return Document(words: []) }
        var coordinationError: NSError?
        var result: Result<Document, Error>?
        NSFileCoordinator().coordinate(readingItemAt: fileURL, options: [], error: &coordinationError) { url in
            result = Result { try self.read(url) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw StoreError.coordinationFailed }
        return try result.get()
    }

    /// Merges explicit additions without losing concurrent app/keyboard updates.
    @discardableResult public func add(_ words: [String]) throws -> [String] {
        try update { current in current.words = Self.normalized(current.words + words) }.words
    }

    /// Three-way edit: remove only words the editor actually saw, retaining concurrent additions.
    @discardableResult public func save(_ edited: [String], replacing original: [String]) throws -> [String] {
        let edited = Self.normalized(edited)
        let removed = Set(Self.normalized(original).map { $0.lowercased() })
            .subtracting(edited.map { $0.lowercased() })
        let originalByKey = Dictionary(uniqueKeysWithValues: Self.normalized(original).map { ($0.lowercased(), $0) })
        let changedWords = edited.filter { originalByKey[$0.lowercased()] != $0 }
        let changed = Set(changedWords.map { $0.lowercased() })
        return try update { current in
            // Untouched editor lines must not overwrite a concurrent spelling/case update or
            // resurrect a concurrently deleted word. Explicit additions/edits get hint priority.
            current.words = Self.normalized(changedWords + current.words.filter {
                !removed.contains($0.lowercased()) && !changed.contains($0.lowercased())
            })
        }.words
    }

    public func setLearningEnabled(_ enabled: Bool) throws {
        _ = try update { $0.learnsFromCorrections = enabled }
    }

    /// Rechecks the opt-out inside the same transaction as the learned addition.
    public func learnCorrection(_ word: String) throws {
        _ = try update { current in
            guard current.learnsFromCorrections else { return }
            current.words = Self.normalized([word] + current.words)
        }
    }

    public static func normalized(_ words: [String]) -> [String] {
        var seen = Set<String>()
        return words.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    private func read(_ url: URL) throws -> Document {
        guard FileManager.default.fileExists(atPath: url.path) else { return Document(words: []) }
        var document = try JSONDecoder().decode(Document.self, from: Data(contentsOf: url))
        guard document.version == 1 else { throw StoreError.unsupportedVersion }
        document.words = Self.normalized(document.words)
        return document
    }

    private func update(_ change: (inout Document) -> Void) throws -> Document {
        lock.lock(); defer { lock.unlock() }
        var directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try directory.setResourceValues(resources)
        var coordinationError: NSError?
        var result: Result<Document, Error>?
        NSFileCoordinator().coordinate(writingItemAt: fileURL, options: .forMerging, error: &coordinationError) { url in
            result = Result {
                var next = try self.read(url)
                change(&next)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(next).write(to: url, options: .atomic)
                return next
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw StoreError.coordinationFailed }
        return try result.get()
    }
}
