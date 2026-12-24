import FluidAudio
import Foundation
import WakeCore

// Usage: WakeProbe <command> [--option value ...]. run.sh calls these; each prints what it needs when an option is missing.
//   clip   --models DIR --wav FILE [--phrase TEXT]           one clip through candidate A, printed
//   asr    --models DIR --corpus DIR --out LINES [filters]   candidate A's models over the corpus, logged for scoring
//   ctc    --models DIR --corpus DIR --out LINES [filters]   candidate B's models over the corpus, logged the same way
//   detect --models DIR --corpus DIR --out LINES [settings]  the recommended detector, live, with its own decisions
//   score  --candidate asr|ctc --logs DIR    --corpus DIR --models DIR --out LINES   every score of every phrase, no models
//   speak  --in LINES --root DIR --out LINES                 make speech with the system voices, with word times
setvbuf(stdout, nil, _IOLBF, 0)

struct Options {
    let values: [String: String]
    init(_ arguments: ArraySlice<String>) {
        var values: [String: String] = [:]
        var name: String?
        for argument in arguments {
            if argument.hasPrefix("--") { name = String(argument.dropFirst(2)); values[name!] = "" } else if let key = name { values[key] = argument; name = nil }
        }
        self.values = values
    }
    func string(_ name: String, _ fallback: String? = nil) -> String {
        if let value = values[name] ?? fallback { return value }
        print("missing --\(name)")
        exit(2)
    }
    func url(_ name: String) -> URL { URL(fileURLWithPath: string(name)) }
    func int(_ name: String, _ fallback: Int) -> Int { values[name].flatMap(Int.init) ?? fallback }
    func double(_ name: String, _ fallback: Double) -> Double { values[name].flatMap(Double.init) ?? fallback }

    /// The manifest's clips, cut down by --kinds a,b --conditions a,b --match TEXT and --shard 0/4.
    func clips(_ corpus: URL) throws -> [Clip] {
        func list(_ name: String) -> Set<String>? { values[name].map { Set($0.split(separator: ",").map(String.init)) } }
        let kinds = list("kinds"), conditions = list("conditions")
        var clips = try readLines(Clip.self, from: corpus.appendingPathComponent("manifest.jsonl"))
        clips = clips.filter { clip in
            kinds?.contains(clip.kind) != false && (conditions == nil || conditions!.contains(clip.condition ?? ""))
                && (values["match"].map { clip.id.contains($0) } ?? true)
        }
        let shard = string("shard", "0/1").split(separator: "/").compactMap { Int($0) }
        // Long streams first, so the shards finish together.
        return clips.sorted { ($0.kind == "positive" ? 1 : 0, $0.id) < ($1.kind == "positive" ? 1 : 0, $1.id) }
            .enumerated().filter { $0.offset % shard[1] == shard[0] }.map(\.element)
    }

    var looks: WakeLooks.Settings {
        let base = WakeLooks.Settings()
        func optional(_ name: String, _ fallback: Int?) -> Int? { values[name] == "none" ? nil : values[name].flatMap(Int.init) ?? fallback }
        return WakeLooks.Settings(
            firstMs: int("first", base.firstMs), everyMs: int("every", base.everyMs), untilMs: optional("until", base.untilMs),
            windowMs: int("window", base.windowMs), threshold: Float(double("threshold", Double(base.threshold))),
            startWithinMs: optional("within", base.startWithinMs))
    }

    var gate: WakeGate.Settings {
        let base = WakeGate.Settings()
        return WakeGate.Settings(
            openAt: Float(double("open", Double(base.openAt))), quietBelow: Float(double("quiet", Double(base.quietBelow))),
            hangoverFrames: int("hang", base.hangoverFrames), preRollFrames: int("pre", base.preRollFrames),
            capFrames: values["cap"].flatMap(Int.init), cooldownFrames: int("cooldown", 0))
    }
}

func readClip(_ corpus: URL, _ clip: Clip) throws -> [Float] {
    try AudioConverter().resampleAudioFile(path: corpus.appendingPathComponent(clip.path).path)
}

guard CommandLine.arguments.count > 1 else { print("usage: WakeProbe <command> [--option value ...]"); exit(2) }
let options = Options(CommandLine.arguments.dropFirst(2))
switch CommandLine.arguments[1] {
case "clip":
    let models = options.url("models"), units = Models.units(options.string("units", "cpu"))
    let runner = await AsrRunner(vad: try await Models.vad(models, units), asr: try await Models.recognizer(models, units),
                                 settings: options.gate)
    let samples = try AudioConverter().resampleAudioFile(path: options.string("wav"))
    let silence = [Float](repeating: 0, count: sampleRate)
    let log = try await runner.run(id: "clip", samples: silence + samples + silence + silence)
    let matcher = WakeMatcher(phrase: options.string("phrase", "hey prometheus"), threshold: 0.75)
    print("\(log.ms) ms of audio, \(log.heardMs) ms behind the gate, vad \(log.vadCost.wall) s, asr \(log.asrCost.wall) s, cpu \(log.asrCost.cpu) s")
    print("vad \(log.vad)")
    for utterance in log.utterances {
        print("utterance \(utterance.openMs)-\(utterance.closeMs) ms")
        for heard in utterance.heard {
            let best = matcher.best(heard.text)
            print("  \(heard.ms) ms \(heard.kind) \"\(heard.text)\" score \(best?.score ?? 0)")
        }
    }
case "asr":
    let models = options.url("models"), units = Models.units(options.string("units", "cpu")), corpus = options.url("corpus")
    let runner = await AsrRunner(vad: try await Models.vad(models, units), asr: try await Models.recognizer(models, units),
                                 settings: options.gate, gain: Float(pow(10, options.double("gain", 0) / 20)))
    let out = try LineWriter(options.url("out"))
    for clip in try options.clips(corpus) {
        try out.write(try await runner.run(id: clip.id, samples: try readClip(corpus, clip)))
    }
case "ctc":
    let models = options.url("models"), units = Models.units(options.string("units", "cpu")), corpus = options.url("corpus")
    let (mel, encoder) = try await Ctc.models(models, units)
    let runner = try SpotRunner(
        vad: try await Models.vad(models, units), ctc: try CtcDirect(mel: mel, encoder: encoder), settings: options.gate,
        windowMs: options.int("window", 3_000), hopMs: options.int("hop", 500), fill: options.string("fill", "tile"),
        store: options.url("out").deletingPathExtension().appendingPathExtension("f16"))
    let out = try LineWriter(options.url("out"))
    for clip in try options.clips(corpus) { try out.write(try await runner.run(id: clip.id, samples: try readClip(corpus, clip))) }
case "ctc-bench":
    // FluidAudio's spotter against the same models called directly: same scores, and where the time goes.
    let models = options.url("models"), units = Models.units(options.string("units", "cpu"))
    let tokenizer = try await Ctc.tokenizer(models), spotter = try await Ctc.spotter(models, units)
    let (mel, encoder) = try await Ctc.models(models, units)
    let direct = try CtcDirect(mel: mel, encoder: encoder)
    let terms = CustomVocabularyContext(terms: [CustomVocabularyTerm(text: "hey prometheus", ctcTokenIds: tokenizer.encode("hey prometheus"))])
    let audio = Ctc.filled(try AudioConverter().resampleAudioFile(path: options.string("wav")), "tile")
    var api = Cost(), whole = Cost(), dp = Cost(), scores: [[Float]] = [[], []]
    for _ in 0..<options.int("rounds", 20) {
        let a = try await api.measure { try await spotter.spotKeywordsWithLogProbs(audioSamples: audio, customVocabulary: terms) }
        let rows = try await whole.measure { try await direct.logProbs(audio) }
        let b = dp.measure { spotter.spotKeywordsFromLogProbs(logProbs: rows, frameDuration: 15.0 / Double(rows.count), customVocabulary: terms) }
        scores[0].append(a.detections.map(\.score).max() ?? .nan)
        scores[1].append(b.detections.map(\.score).max() ?? .nan)
    }
    let rounds = Double(scores[0].count)
    for (name, cost) in [("FluidAudio spotter", api), ("direct", whole), ("  mel model", direct.melCost), ("  encoder model", direct.encoderCost), ("scoring", dp)] {
        print("\(name): \(String(format: "%.1f ms elapsed, %.1f ms cpu", cost.wall / rounds * 1e3, cost.cpu / rounds * 1e3)) per look")
    }
    print("scores \(Set(scores[0])) \(Set(scores[1]))")
case "ctc-text":
    // What the CTC model hears in one file, frame by frame: its favourite symbol and how sure it is.
    let models = options.url("models"), units = Models.units(options.string("units", "cpu"))
    let tokenizer = try await Ctc.tokenizer(models), spotter = try await Ctc.spotter(models, units)
    let vocabulary = try Ctc.vocabulary(models)
    let phrase = options.string("phrase", "hey prometheus")
    let term = CustomVocabularyTerm(text: phrase, ctcTokenIds: tokenizer.encode(phrase))
    var audio = try AudioConverter().resampleAudioFile(path: options.string("wav"))
    audio = Ctc.filled(audio, options.string("fill", "zero"))
    let result = try await spotter.spotKeywordsWithLogProbs(
        audioSamples: audio, customVocabulary: CustomVocabularyContext(terms: [term]),
        minScore: Float(options.double("min", -200)))
    print("\(result.totalFrames) frames of \(result.frameDuration) s, blank \(spotter.blankId)")
    print(result.logProbs.map { row in
        let best = row.indices.max { row[$0] < row[$1] }!
        return "\(vocabulary[best] ?? "-")\(best == spotter.blankId ? "" : String(format: "(%.1f)", row[best]))"
    }.joined(separator: " "))
    for found in result.detections { print("found \(found.term.text) score \(found.score) at \(found.startTime)-\(found.endTime)") }
case "detect":
    let models = options.url("models"), units = Models.units(options.string("units", "cpu")), corpus = options.url("corpus")
    let (mel, encoder) = try await Ctc.models(models, units)
    let vocabulary = try Ctc.vocabulary(models)
    let clips = try options.clips(corpus)
    let typed = Set(try readLines(Clip.self, from: corpus.appendingPathComponent("manifest.jsonl")).filter { $0.kind == "positive" }.compactMap(\.phrase))
    func scorer(_ phrase: String) throws -> CtcPhrase {
        guard let scorer = CtcPhrase(phrase: phrase, vocabulary: vocabulary, blank: vocabulary.count) else { throw ProbeError("cannot spell \(phrase)") }
        return scorer
    }
    let detector = Detector(
        vad: try await Models.vad(models, units), ctc: try CtcDirect(mel: mel, encoder: encoder), gate: options.gate, looks: options.looks,
        recognizer: options.values["rest"] == nil ? nil : try await Models.recognizer(models, units), runUpMs: options.int("rest", 0))
    let out = try LineWriter(options.url("out"))
    for clip in clips {
        // Its own phrase where someone says it, every typed phrase one by one everywhere else.
        let own = ["positive", "real", "name"].contains(clip.kind) ? clip.phrase : nil
        try out.write(try await detector.run(id: clip.id, samples: try readClip(corpus, clip),
                                             phrases: try (own.map { [$0] } ?? typed.sorted()).map(scorer)))
    }
case "score":
    try await Scorer(options).run()
case "speak":
    let out = try LineWriter(options.url("out"))
    for line in try await speakAll(try readLines(SpeakLine.self, from: options.url("in")), root: options.url("root")) {
        try out.write(line)
    }
default:
    print("unknown command \(CommandLine.arguments[1])")
    exit(2)
}
