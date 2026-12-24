import FluidAudio
import Foundation
import WakeCore

// Usage: WakeProbe <command> [--option value ...]. run.sh calls these; each prints what it needs when an option is missing.
//   clip   --models DIR --wav FILE [--phrase TEXT]           one clip through candidate A, printed
//   asr    --models DIR --corpus DIR --out LINES [filters]   candidate A's models over the corpus, logged for scoring
//   ctc    --models DIR --corpus DIR --terms A,B --out LINES candidate B's models over the corpus, logged the same way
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

    var gate: WakeGate.Settings {
        let base = WakeGate.Settings()
        return WakeGate.Settings(
            openAt: Float(double("open", Double(base.openAt))), quietBelow: Float(double("quiet", Double(base.quietBelow))),
            hangoverFrames: int("hang", base.hangoverFrames), preRollFrames: int("pre", base.preRollFrames),
            capFrames: values["cap"].flatMap(Int.init), cooldownFrames: 0)
    }
}

func loadCtcTokenizer(_ models: URL) async throws -> CtcTokenizer {
    if !CtcModels.modelsExist(at: Ctc.folder(models)) { try await CtcModels.download(to: Ctc.folder(models)) }
    return try await Ctc.tokenizer(models)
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
    let tokenizer = try await loadCtcTokenizer(models)
    let terms = CustomVocabularyContext(terms: options.string("terms").split(separator: ",").flatMap { text in
        tokenizer.encodeVariants(String(text)).map { CustomVocabularyTerm(text: String(text), ctcTokenIds: $0) }
    })
    for (index, term) in terms.terms.enumerated() { print("term \(index): \(term.text) \(term.ctcTokenIds ?? [])") }
    let runner = SpotRunner(vad: try await Models.vad(models, units), spotter: try await Ctc.spotter(models, units),
                            settings: options.gate, windowMs: options.int("window", 3_000), hopMs: options.int("hop", 500),
                            fill: options.string("fill", "zero"))
    let out = try LineWriter(options.url("out"))
    for clip in try options.clips(corpus) {
        try out.write(try await runner.run(id: clip.id, samples: try readClip(corpus, clip), terms: terms))
    }
case "ctc-text":
    // What the CTC model hears in one file, frame by frame: its favourite symbol and how sure it is.
    let models = options.url("models"), units = Models.units(options.string("units", "cpu"))
    let tokenizer = try await loadCtcTokenizer(models), spotter = try await Ctc.spotter(models, units)
    let vocabulary = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: Ctc.folder(models).appendingPathComponent("vocab.json")))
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
        return "\(vocabulary[String(best)] ?? "-")\(best == spotter.blankId ? "" : String(format: "(%.1f)", row[best]))"
    }.joined(separator: " "))
    for found in result.detections { print("found \(found.term.text) score \(found.score) at \(found.startTime)-\(found.endTime)") }
case "speak":
    let out = try LineWriter(options.url("out"))
    for line in try await speakAll(try readLines(SpeakLine.self, from: options.url("in")), root: options.url("root")) {
        try out.write(line)
    }
default:
    print("unknown command \(CommandLine.arguments[1])")
    exit(2)
}
