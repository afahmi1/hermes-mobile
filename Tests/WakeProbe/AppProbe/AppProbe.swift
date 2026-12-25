import Foundation
import FluidAudio

struct AppProbeError: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}

struct Clip: Decodable {
    var id, path, kind: String
    var phrase, voice, condition: String?
    var startMs, phraseEndMs: Int?
}

/// What the app's detector did with one clip. Clip names, counts, scores, sample numbers and times, never words.
struct Trial: Codable {
    let id: String, chunk: Int, samples: Int, looks: Int, lookCPU: Double, lookMsP50: Int, lookMsP90: Int
    let gateSeconds: Double, cpu: Double, wakes: Int
    let firstEnd: Int64?, firstFeedEnd: Int?, bestScore: Float?
    var group: String? = nil, stored: Float? = nil, again: Float? = nil, errorMs: Double? = nil
}

/// Runs the app's own detector files (run-app.sh copies them in) over the W1 corpus, fed in chunks like a microphone.
@main
struct AppProbe {
    static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let args = CommandLine.arguments
        guard args.count == 5 else { throw AppProbeError("WakeAppProbe CHECK W1-SCRATCH RESULTS RAW-JSONL") }
        try await AppProbe(root: URL(fileURLWithPath: args[2]), output: URL(fileURLWithPath: args[3]),
                           raw: URL(fileURLWithPath: args[4])).run(args[1])
    }

    static let enrolledVoices: Set = ["Samantha", "Daniel", "Moira", "Karen"]
    let root: URL, output: URL, clips: [Clip], phrases: [String], detector: FluidWakeDetector
    private let raw: FileHandle, encoder = JSONEncoder()

    private init(root: URL, output: URL, raw: URL) throws {
        self.root = root
        self.output = output
        clips = try Self.read(Clip.self, root.appendingPathComponent("corpus/manifest.jsonl")).sorted { $0.id < $1.id }
        phrases = Set(clips.filter { $0.kind == "positive" }.compactMap(\.phrase)).sorted()
        let models = root.appendingPathComponent("models")
        guard phrases.count == 4, FluidWakeDetector.isInstalled(at: models) else { throw AppProbeError("missing W1 phrases or models") }
        detector = FluidWakeDetector(modelDirectory: models)
        encoder.outputFormatting = [.sortedKeys]
        try Data().write(to: raw)
        self.raw = try FileHandle(forWritingTo: raw)
    }

    static func read<T: Decodable>(_ type: T.Type, _ path: URL) throws -> [T] {
        let decoder = JSONDecoder()
        return try String(contentsOf: path, encoding: .utf8).split(separator: "\n").map { try decoder.decode(type, from: Data($0.utf8)) }
    }

    func write(_ row: some Encodable) throws {
        var data = try encoder.encode(row)
        data.append(10)
        try raw.write(contentsOf: data)
    }

    func audio(_ clip: Clip) throws -> [Float] {
        try AudioConverter().resampleAudioFile(path: root.appendingPathComponent("corpus/\(clip.path)").path)
    }

    func replay(_ id: String, _ samples: [Float], armed: [String], chunk: Int = 1024, tuning: WakeTuning = .standard) async throws -> Trial {
        let cpu = Self.cpu()
        try await detector.prepare(.init(phrase: armed[0], variants: Array(armed.dropFirst())), tuning: tuning)
        var firstEnd: Int64?, firstFeedEnd: Int?, count = 0
        for offset in stride(from: 0, to: samples.count, by: chunk) {
            let end = min(offset + chunk, samples.count)
            if let event = await detector.feed(Array(samples[offset..<end])) {
                if firstEnd == nil { firstEnd = event.phraseEnd; firstFeedEnd = end }
                count += 1
            }
        }
        let stats = await detector.stats(), metrics = await detector.probeMetrics()
        guard metrics.failures == 0, samples.count == Int((16_000 * stats.fedSeconds).rounded()), stats.wakes == count else {
            throw AppProbeError("inference, feed or event count failed for \(id)")
        }
        return Trial(id: id, chunk: chunk, samples: samples.count, looks: stats.looks, lookCPU: metrics.lookCPU,
                     lookMsP50: stats.lookMsP50, lookMsP90: stats.lookMsP90, gateSeconds: stats.gateOpenSeconds,
                     cpu: Self.cpu() - cpu, wakes: count, firstEnd: firstEnd, firstFeedEnd: firstFeedEnd, bestScore: metrics.bestScore)
    }

    private func run(_ check: String) async throws {
        let start = ContinuousClock.now
        try await detector.prepare(.init(phrase: phrases[0], variants: []), tuning: .standard)
        let load = start.duration(to: .now).components
        print("model_load_s=\(Double(load.seconds) + Double(load.attoseconds) / 1e18)")
        let clean = clips.filter { $0.kind == "positive" && $0.condition == "clean" }
        switch check {
        case "missing": try await missing()
        case "download": try await download()
        case "enrollment": try await enrollment(clean)
        case "teaching": try await teaching()
        case "compare": try await compare()
        case "hits", "readers": try await hits(check)
        case "same-breath": try await sameBreath(clean.filter { $0.phraseEndMs != nil })
        case "after-talk": try await afterTalk(clean)
        case "failures": try await failures(clean)
        case "chunks": try await chunks(Self.spread(clean, count: 40))
        case "tail-on", "tail-off": try await hour(check, phrases.map { [$0] })
        case "enrolled-speech":
            // Each phrase with the spellings of all four voices, so more than any one person would arm.
            let (spellings, _) = try await spellings()
            let sets = phrases.map { phrase in [phrase] + spellings.keys.sorted().filter { $0.hasPrefix(phrase + "|") }.flatMap { spellings[$0]! } }
            try await hour(check, sets, limit: 24 * 3_600)
        default: throw AppProbeError("unknown check")
        }
    }

    /// Without models, or with a download cut short, the detector says so, hears nothing and creates nothing.
    private func missing() async throws {
        let files = FileManager.default, half = output.appendingPathComponent("tmp/half-installed")
        try? files.removeItem(at: half)
        try files.createDirectory(at: half, withIntermediateDirectories: true)
        for folder in ["ctc", "vad"] {
            try files.copyItem(at: root.appendingPathComponent("models/\(folder)"), to: half.appendingPathComponent(folder))
        }
        guard FluidWakeDetector.isInstalled(at: half) else { throw AppProbeError("a whole copy does not count as installed") }
        let weights = half.appendingPathComponent("ctc/\(Repo.parakeetCtc110m.folderName)/\(ModelNames.CTC.audioEncoderPath)/weights/weight.bin")
        try files.moveItem(at: weights, to: weights.appendingPathExtension("partial"))
        for path in [output.appendingPathComponent("tmp/never-downloaded"), half] {
            let existed = files.fileExists(atPath: path.path), detector = FluidWakeDetector(modelDirectory: path)
            guard !FluidWakeDetector.isInstalled(at: path) else { throw AppProbeError("\(path.lastPathComponent) counts as installed") }
            do {
                try await detector.prepare(.init(phrase: phrases[0], variants: []), tuning: .standard)
                throw AppProbeError("prepare succeeded without models")
            } catch FluidWakeDetector.Failure.modelsMissing {}
            guard await detector.spell([]) == nil, await detector.feed([0]) == nil, await detector.stats() == WakeStats(),
                  files.fileExists(atPath: path.path) == existed else { throw AppProbeError("a detector without models did not fail closed") }
        }
        try files.removeItem(at: half)
        print("missing n=2 never_downloaded=refused interrupted_download=refused")
    }

    private static func key(_ clip: Clip) -> String { (clip.phrase ?? "") + "|" + (clip.voice ?? "") }

    /// What each of the four voices would have saved for each phrase, and how many of the 80 takes gave a spelling.
    private func spellings() async throws -> (variants: [String: [String]], usable: Int) {
        let takes = Dictionary(grouping: clips.filter { $0.kind == "enroll" && Self.enrolledVoices.contains($0.voice ?? "") }, by: Self.key)
        guard takes.count == 16, takes.values.allSatisfy({ $0.count == 5 }) else { throw AppProbeError("missing W1 enrollment takes") }
        var variants: [String: [String]] = [:], spelled = 0
        for group in takes.keys.sorted() {
            var heard: [String] = []
            for clip in takes[group]! { if let spelling = await detector.spell(try audio(clip)) { heard.append(spelling) } }
            spelled += heard.count
            variants[group] = WakeEnrollment.variants(phrase: takes[group]![0].phrase!, heard: heard)
        }
        return (variants, spelled)
    }

    private func enrollment(_ clean: [Clip]) async throws {
        let (variants, spelled) = try await spellings()
        let own = clean.filter { Self.enrolledVoices.contains($0.voice ?? "") }
        guard own.count == 64 else { throw AppProbeError("missing enrolled clean clips") }
        var wakes = 0
        for clip in own {
            let row = try await replay(clip.id, audio(clip), armed: [clip.phrase!] + variants[Self.key(clip), default: []])
            wakes += row.wakes > 0 ? 1 : 0
            try write(row)
        }
        print("enrollment n=\(own.count) takes=80 usable_spellings=\(spelled) unique_variants=\(variants.values.reduce(0) { $0 + $1.count }) wakes=\(wakes)")
    }

    private func sameBreath(_ timed: [Clip]) async throws {
        var errors: [Double] = []
        for clip in timed {
            var row = try await replay(clip.id, audio(clip), armed: [clip.phrase!])
            row.errorMs = row.firstEnd.map { Double($0) / 16 - Double(clip.phraseEndMs!) }
            if let error = row.errorMs { errors.append(error) }
            try write(row)
        }
        guard errors.count >= 60 else { throw AppProbeError("fewer than 60 phrase ends") }
        let distance = errors.map(abs)
        print("same-breath n=\(errors.count) attempted=\(timed.count) signed_p50_ms=\(Self.percentile(errors, 0.5)) signed_p90_ms=\(Self.percentile(errors, 0.9)) abs_p50_ms=\(Self.percentile(distance, 0.5)) abs_p90_ms=\(Self.percentile(distance, 0.9))")
    }

    private func chunks(_ clips: [Clip]) async throws {
        var matched = 0, matchedEnd = 0, wakes = 0
        for clip in clips {
            let samples = try audio(clip)
            var trials: [Trial] = []
            for size in [160, 1024, 4800] { trials.append(try await replay(clip.id, samples, armed: [clip.phrase!], chunk: size)) }
            try trials.forEach(write)
            wakes += trials[1].wakes > 0 ? 1 : 0
            matched += Set(trials.map(\.wakes)).count == 1 ? 1 : 0
            matchedEnd += Set(trials.map(\.firstEnd)).count == 1 ? 1 : 0
        }
        print("chunks n=\(clips.count) matched=\(matched) identical_end=\(matchedEnd) wake_clips=\(wakes)")
        guard clips.count == 40, matched == clips.count else { throw AppProbeError("chunk-size wakes changed") }
    }

    /// An hour of people reading, or all of it (2.35 h), with every phrase and spelling armed at once.
    private func hour(_ check: String, _ sets: [[String]], limit: Int = 3_600) async throws {
        var tuning = WakeTuning.standard
        if check == "tail-off" { tuning.tailEvery = 0 }
        var samples = 0, looks = 0, count = 0, wakes = 0, lookCPU = 0.0, cpu = 0.0, open = 0.0, p50: [Double] = [], p90: [Double] = []
        let goal = limit * 16_000
        for clip in clips where clip.kind == "speech" && samples < goal {
            let input = Array(try audio(clip).prefix(goal - samples))
            let trial = try await replay(clip.id, input, armed: sets.flatMap { $0 }, tuning: tuning)
            try write(trial)
            // They share a look and a cooldown, so a stream that woke is counted again one phrase at a time.
            if trial.wakes > 0 {
                for set in sets {
                    let alone = try await replay("\(clip.id)#\(set[0].split(separator: " ").last!)", input, armed: set, tuning: tuning)
                    wakes += alone.wakes
                    try write(alone)
                    guard alone.wakes > 0, set.count > 1 else { continue }
                    let typed = try await replay("\(clip.id)#typed", input, armed: [set[0]], tuning: tuning)
                    try write(typed)
                    print("\(check) woke \(clip.id) phrase=\(set[0].replacingOccurrences(of: " ", with: "_")) wakes=\(alone.wakes) as_typed=\(typed.wakes)")
                }
            }
            samples += trial.samples; looks += trial.looks; count += 1; lookCPU += trial.lookCPU; cpu += trial.cpu; open += trial.gateSeconds
            p50.append(Double(trial.lookMsP50)); p90.append(Double(trial.lookMsP90))
        }
        guard samples >= 3_600 * 16_000, looks > 0 else { throw AppProbeError("fewer than 60 minutes or no looks") }
        let seconds = Double(samples) / 16_000
        print("\(check) n=\(count) phrases=\(sets.count) spellings=\(sets.reduce(0) { $0 + $1.count }) seconds=\(seconds) gate_open_pct=\(open * 100 / seconds) looks=\(looks) looks_per_s=\(Double(looks) / seconds) false_accepts=\(wakes) cpu_s_per_look=\(lookCPU / Double(looks)) look_ms_p50=\(Self.percentile(p50, 0.5)) look_ms_p90=\(Self.percentile(p90, 0.5)) cpu_pct_one_core=\(cpu * 100 / seconds)")
    }

    static func score(_ score: Float?) -> String { score.map { String(format: "%.3f", $0) } ?? "none" }
    static func spread<T>(_ input: [T], count: Int) -> [T] {
        input.count > count ? (0..<count).map { input[$0 * input.count / count] } : input
    }
    static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        values.sorted()[Int((Double(values.count) * fraction).rounded(.up)) - 1]
    }
    private static func cpu() -> Double {
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}
