import FluidAudio
import Foundation
import WakeCore

/// Every score a phrase got on one clip, so thresholds can be swept without the models. Corpus/tables.py reads these.
struct ScoreLine: Codable {
    struct Event: Codable {
        var ms: Int
        var score: Double
        /// Where in the audio the phrase was found (candidate B only).
        var startMs: Int?
        var endMs: Int?
        /// Index of the utterance (one opening of the gate) and what was said after the phrase (candidate A only).
        var utterance: Int
        var rest: String?
    }

    var id: String
    var phrase: String
    var events: [Event]
}

struct Scorer {
    let options: Options
    let corpus: URL
    let clips: [Clip]

    init(_ options: Options) throws {
        self.options = options
        corpus = options.url("corpus")
        clips = try options.clips(corpus)
    }

    /// Every log in the --logs folder.
    private func logs<T: Decodable>(_ type: T.Type) throws -> [(URL, [T])] {
        try FileManager.default.contentsOfDirectory(at: options.url("logs"), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jsonl" }.sorted { $0.path < $1.path }.map { ($0, try readLines(T.self, from: $0)) }
    }

    /// The phrases to look for on a clip: its own, and on clips without the phrase every phrase of the set.
    private func phrases(_ clip: Clip, all: [String]) -> [String] {
        ["positive", "real", "name", "enroll"].contains(clip.kind) ? [clip.phrase ?? ""] : all
    }

    func run() async throws {
        // The four typed phrases, the 1,072 sentence openings, or a file with one phrase per line.
        let set = options.string("phrases", "typed"), wanted = set == "real" ? "real" : "positive"
        let manifest = try readLines(Clip.self, from: corpus.appendingPathComponent("manifest.jsonl"))
        let file = try? String(contentsOf: URL(fileURLWithPath: set), encoding: .utf8)
        let all = file.map { $0.split(separator: "\n").map(String.init) }
            ?? Array(Set(manifest.filter { $0.kind == wanted }.compactMap(\.phrase))).sorted()
        let byId = Dictionary(uniqueKeysWithValues: clips.map { ($0.id, $0) })
        let lines = options.string("candidate") == "asr" ? try await asr(byId, all) : try await ctc(byId, all)
        let out = try LineWriter(options.url("out"))
        // Thousands of phrases over hours of speech: keep only the ones that came close.
        for line in lines where set == "typed" || !line.events.isEmpty { try out.write(line) }
        print("\(lines.count) lines in \(options.string("out"))")
    }

    // MARK: Candidate A

    private func asr(_ clips: [String: Clip], _ all: [String]) async throws -> [ScoreLine] {
        let logs = Dictionary(uniqueKeysWithValues: try logs(AsrLog.self).flatMap { $0.1 }.map { ($0.id, $0) })
        // What the recognizer wrote for each enrollment take, by phrase and voice.
        var takes: [String: [String: [String]]] = [:]
        let manifest = try readLines(Clip.self, from: corpus.appendingPathComponent("manifest.jsonl"))
        for clip in manifest where clip.kind == "enroll" {
            guard let log = logs[clip.id], let phrase = clip.phrase, let voice = clip.voice else { continue }
            takes[phrase, default: [:]][voice, default: []].append(log.utterances.compactMap { $0.heard.last?.text }.joined(separator: " "))
        }
        let enroll = options.string("enroll", "none"), anywhere = options.string("where", "start") == "anywhere"
        let pause = options.int("pause", 800), floor = options.double("floor", 0.5)

        func variants(_ phrase: String, _ voice: String?) -> [String]? {
            let voices = takes[phrase] ?? [:]
            switch enroll {
            case "others": return WakeEnrollment.variants(phrase: phrase, heard: voices.filter { $0.key != voice }.flatMap(\.value).sorted())
            // On clips without a speaker of the corpus, as if the first enrolled voice were his.
            case "own": return voices[voice ?? "Samantha"].map { WakeEnrollment.variants(phrase: phrase, heard: $0) }
            default: return []
            }
        }
        return try await each(Array(clips.values).sorted { $0.id < $1.id }) { clip in
            guard let log = logs[clip.id] else { return [] }
            return phrases(clip, all: all).compactMap { phrase in
                guard let variants = variants(phrase, clip.kind == "positive" ? clip.voice : nil) else { return nil }
                let matcher = WakeMatcher(phrase: phrase, variants: variants, threshold: 0)
                var line = ScoreLine(id: clip.id, phrase: phrase, events: [])
                for (index, utterance) in log.utterances.enumerated() {
                    var transcript = WakeTranscript(pauseMs: pause), best = floor - 0.0001
                    for heard in utterance.heard {
                        let text = transcript.add(heard.text, atMs: heard.ms)
                        let found = anywhere ? matcher.bestAnywhere(heard.text) : matcher.best(text)
                        guard let found, found.score > best || (heard.kind == "final" && best >= floor) else { continue }
                        best = max(best, found.score)
                        line.events.append(.init(ms: heard.ms, score: found.score, utterance: index, rest: found.rest))
                    }
                }
                return line
            }
        }
    }

    // MARK: Candidate B

    private func ctc(_ clips: [String: Clip], _ all: [String]) async throws -> [ScoreLine] {
        let vocabulary = try Ctc.vocabulary(options.url("models")), blank = vocabulary.count
        let tokenizer = try await Ctc.tokenizer(options.url("models"))
        let fluid = options.string("scorer", "letters") == "fluid", floor = options.double("floor", fluid ? -8 : -2)
        let spotter = fluid ? try await Ctc.spotter(options.url("models"), .cpuOnly) : nil
        var scorers: [String: CtcPhrase] = [:]
        for phrase in Set(all + clips.values.compactMap(\.phrase)) { scorers[phrase] = CtcPhrase(phrase: phrase, vocabulary: vocabulary, blank: blank) }
        let ready = scorers
        var lines: [ScoreLine] = []
        for (url, logs) in try logs(SpotLog.self) {
            let store = try Data(contentsOf: url.deletingPathExtension().appendingPathExtension("f16"), options: .alwaysMapped)
            lines += try await each(logs) { log in
                guard let clip = clips[log.id] else { return [] }
                let looks = log.looks.map { look in (look, Self.rows(store, look)) }
                return phrases(clip, all: all).map { phrase in
                    var line = ScoreLine(id: clip.id, phrase: phrase, events: [])
                    for (look, rows) in looks {
                        var hit: (score: Float, start: Int, end: Int)?
                        if let spotter {
                            let term = CustomVocabularyTerm(text: phrase, ctcTokenIds: tokenizer.encode(phrase))
                            hit = spotter.spotKeywordsFromLogProbs(logProbs: rows, frameDuration: 0.08, customVocabulary: CustomVocabularyContext(terms: [term]))
                                .detections.max { $0.score < $1.score }.map { ($0.score, $0.startFrame, $0.endFrame) }
                        } else {
                            hit = ready[phrase]?.best(rows).map { ($0.score, $0.start, $0.end) }
                        }
                        guard let hit, Double(hit.score) >= floor else { continue }
                        line.events.append(.init(ms: look.ms, score: Double(hit.score), startMs: look.fromMs + hit.start * 80,
                                                 endMs: look.fromMs + hit.end * 80, utterance: (log.openMs.lastIndex { $0 <= look.ms }) ?? 0))
                    }
                    return line
                }
            }
        }
        return lines
    }

    static func rows(_ store: Data, _ look: Look) -> [[Float]] {
        store.withUnsafeBytes { bytes in
            let all = bytes.bindMemory(to: Float16.self)
            return (0..<look.rows).map { row in
                let from = (look.row + row) * SpotRunner.symbols
                return (from..<(from + SpotRunner.symbols)).map { Float(all[$0]) }
            }
        }
    }

    /// `work` over the items on all cores, results in order.
    private func each<T>(_ items: [T], _ work: @escaping (T) -> [ScoreLine]) async throws -> [ScoreLine] {
        var results = [[ScoreLine]](repeating: [], count: items.count)
        results.withUnsafeMutableBufferPointer { buffer in
            let target = buffer
            DispatchQueue.concurrentPerform(iterations: items.count) { index in
                let lines = work(items[index])
                target[index] = lines
            }
        }
        return results.flatMap { $0 }
    }
}
