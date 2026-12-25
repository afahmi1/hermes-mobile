#if canImport(FluidAudio)
import Foundation
import CoreML
import FluidAudio

/// Await calls from one input task, in stream order. A detached command reader owns all model calls and state,
/// so the next command cannot enter a model even while a previous prediction is suspended.
final class FluidWakeDetector: WakeDetecting {
    enum Failure: LocalizedError {
        case modelsMissing, noRoom, invalidOutput, phrase(WakePhraseCheck.Problem)
        var errorDescription: String? {
            switch self {
            case .modelsMissing: return "Standby needs its wake models before it can listen."
            case .noRoom: return "There isn't enough room for the wake models."
            case .invalidOutput: return "The wake models could not be read."
            case .phrase: return "The wake phrase is not supported."
            }
        }
    }

    /// What the download question shows: the files FluidAudio 0.17.7 fetches, 103.9 MB on 2026-12-24.
    static let downloadBytes: Int64 = 105_000_000
    /// Core ML also keeps a compiled copy of the encoder in the app's caches: 439 MB on the Mac, not measured on a phone.
    /// Where it could not be stored, the Mac compiled at every load and held about 1 GB instead of 60 MB.
    static let compiledBytes: Int64 = 440_000_000
    private let input: AsyncStream<Command>.Continuation
    private let directory: URL?

    init(modelDirectory: URL? = nil) {
        let (commands, input) = AsyncStream.makeStream(of: Command.self)
        self.input = input
        directory = modelDirectory
        // The voice recognizer's priority. A look takes 60 ms on the Mac's performance cores and 440 ms on its efficiency
        // cores, too slow for one every half second.
        Task.detached(priority: .userInitiated) {
            var state: Stream?
            for await command in commands {
                switch command {
                case .prepare(let phrases, let tuning, let reply):
                    state?.phrase = nil
                    state?.reset()
                    if state?.failures.broken == true { state = nil }
                    do {
                        if let problem = WakePhraseCheck.problem(phrases.phrase) { throw Failure.phrase(problem) }
                        if state == nil { state = try await Stream(models: WakeModels.load(at: modelDirectory)) }
                        try state?.prepare(phrases, tuning: tuning)
                        reply.resume()
                    } catch { reply.resume(throwing: error) }
                case .feed(let samples, let reply): reply.resume(returning: await state?.feed(samples))
                case .spell(let samples, let reply):
                    if state == nil { state = try? await Stream(models: WakeModels.load(at: modelDirectory)) }
                    reply.resume(returning: try? await state?.spell(samples))
                case .reset(let reply): state?.reset(); reply.resume()
                case .stats(let reply): reply.resume(returning: state?.stats ?? WakeStats())
#if HM_WAKE_PROBE
                case .metrics(let reply): reply.resume(returning: state?.metrics ?? ProbeMetrics())
                case .break(let part, let reply): state?.dead = part; reply.resume()
                case .scoreWindow(let samples, let reply):
                    do { reply.resume(returning: try await state?.scoreWindow(samples)) }
                    catch { reply.resume(throwing: error) }
#endif
                }
            }
        }
    }

    deinit { input.finish() }

    static func isInstalled(at root: URL? = nil) -> Bool { WakeModels.installed(at: root) }

    /// Explicit user-facing download, and the repair when the files turn out broken. It does not wait in line with the
    /// audio, and cancelling keeps what has arrived for the next try. The progress callback runs off-main; hop to MainActor
    /// for UI.
    func downloadModels(progress: @escaping @Sendable (Double) -> Void) async throws {
        try await Self.downloads.run { [directory] in try await WakeModels.download(at: directory, progress: progress) }
    }
    private static let downloads = WakeDownloads()

    static func phraseProblem(_ phrase: String, at root: URL? = nil) throws -> WakePhraseCheck.Problem? {
        if let problem = WakePhraseCheck.problem(phrase) { return problem }
        let vocabulary = try WakeModels.vocabulary(at: root)
        return WakePhraseCheck.problem(phrase, vocabulary: vocabulary, blank: vocabulary.count)
    }

    func prepare(_ phrases: WakePhraseSet, tuning: WakeTuning) async throws {
        try await withCheckedThrowingContinuation { _ = input.yield(.prepare(phrases, tuning, $0)) }
    }

    func feed(_ samples: [Float]) async -> WakeEvent? {
        await withCheckedContinuation { _ = input.yield(.feed(samples, $0)) }
    }

    /// Transient spelling of an isolated enrollment take, never written to disk or logged.
    func spell(_ samples: [Float]) async -> String? { await withCheckedContinuation { _ = input.yield(.spell(samples, $0)) } }
    func reset() async { await withCheckedContinuation { _ = input.yield(.reset($0)) } }
    func stats() async -> WakeStats { await withCheckedContinuation { _ = input.yield(.stats($0)) } }

    private enum Command: Sendable {
        case prepare(WakePhraseSet, WakeTuning, CheckedContinuation<Void, Error>)
        case feed([Float], CheckedContinuation<WakeEvent?, Never>)
        case spell([Float], CheckedContinuation<String?, Never>)
        case reset(CheckedContinuation<Void, Never>), stats(CheckedContinuation<WakeStats, Never>)
#if HM_WAKE_PROBE
        case metrics(CheckedContinuation<ProbeMetrics, Never>)
        case `break`(ProbePart, CheckedContinuation<Void, Never>)
        case scoreWindow([Float], CheckedContinuation<Float?, Error>)
#endif
    }

#if HM_WAKE_PROBE
    struct ProbeMetrics: Sendable { var bestScore: Float?; var lookCPU: Double = 0; var failures = 0 }
    func probeMetrics() async -> ProbeMetrics { await withCheckedContinuation { _ = input.yield(.metrics($0)) } }
    enum ProbePart: Sendable { case gate, looks }
    /// From now on the models that are loaded refuse to run, as Core ML can. Loaded anew they work.
    func probeBreak(_ part: ProbePart) async { await withCheckedContinuation { _ = input.yield(.break(part, $0)) } }
    /// Re-score a historical input range to separate schedule differences from inference differences.
    func probeScoreWindow(_ samples: [Float]) async throws -> Float? {
        try await withCheckedThrowingContinuation { _ = input.yield(.scoreWindow(samples, $0)) }
    }
#endif

    private struct Stream {
        let models: WakeModels
        var phrase: WakePhrase?
        var tuning = WakeTuning.standard
        var gate = WakeGate(tuning: .standard), schedule = WakeLooks(tuning: .standard)
        var framer = WakeFramer(frameSize: VadManager.chunkSize)
        var vadState = VadStreamState.initial()
        var history: [Float] = []
        var openSamples: Int64 = 0
        var looks = 0, wakes = 0
        var times: [Int] = []
        var failures = WakeFailures()
#if HM_WAKE_PROBE
        var metrics = ProbeMetrics(), dead: ProbePart?
        func scoreWindow(_ samples: [Float]) async throws -> Float? {
            guard !samples.isEmpty else { return nil }
            return phrase?.best(try await models.rows(samples[...]))?.hit.score
        }
#endif

        mutating func prepare(_ phrases: WakePhraseSet, tuning: WakeTuning) throws {
            let vocabulary = models.vocab, blank = vocabulary.count
            if let problem = WakePhraseCheck.problem(phrases.phrase, vocabulary: vocabulary, blank: blank) { throw Failure.phrase(problem) }
            // Preserve index positions for invalid entries in old or hand-edited saved sets.
            let variants = phrases.variants.map { WakePhraseCheck.problem($0) == nil ? $0 : "" }
            phrase = WakePhrase(typed: phrases.phrase, variants: variants, vocabulary: vocabulary, blank: blank)
            self.tuning = tuning.clamped()
            reset()
        }

        mutating func reset() {
            gate = WakeGate(tuning: tuning); schedule = WakeLooks(tuning: tuning); framer.reset()
            vadState = .initial(); history = []; openSamples = 0; looks = 0; wakes = 0; times = []
            failures.reset()
#if HM_WAKE_PROBE
            metrics = ProbeMetrics()
#endif
        }

        var stats: WakeStats {
            let ordered = times.sorted()
            func percentile(_ fraction: Double) -> Int {
                ordered.isEmpty ? 0 : ordered[Int((Double(ordered.count) * fraction).rounded(.up)) - 1]
            }
            return WakeStats(fedSeconds: Double(framer.fed) / 16_000, gateOpenSeconds: Double(openSamples) / 16_000,
                             looks: looks, lookMsP50: percentile(0.5), lookMsP90: percentile(0.9), wakes: wakes, failures: failures.count)
        }

        mutating func feed(_ samples: [Float]) async -> WakeEvent? {
            guard let phrase else { return nil }
            var offset = 0, first: WakeEvent?
            let size = VadManager.chunkSize, pre = tuning.prerollFrames * size
            let openLimit = max(Int(WakeGate.samples(tuning.windowSeconds)), pre + size)
            while let frame = framer.take(from: samples, offset: &offset) {
                let end = frame.start + Int64(size)
                var looking = false
                do {
#if HM_WAKE_PROBE
                    if dead == .gate { throw Failure.invalidOutput }
#endif
                    let result = try await models.vad.processStreamingChunk(frame.samples, state: vadState)
                    vadState = result.state
                    failures.gate(ok: true)
                    let step = gate.step(result.probability, from: frame.start)
                    history.append(contentsOf: frame.samples)
                    let limit = step == .idle ? pre : openLimit
                    if history.count > limit { history.removeFirst(history.count - limit) }
                    if step == .idle { continue }
                    let origin = end - Int64(history.count)
                    if step == .open { schedule.begin(at: max(origin, frame.start - Int64(pre))) }
                    openSamples += Int64(size)
                    if let range = schedule.due(through: end, closing: step == .close) {
                        let start = ContinuousClock.now
#if HM_WAKE_PROBE
                        let cpu = clock()
#endif
                        looking = true
#if HM_WAKE_PROBE
                        if dead == .looks { throw Failure.invalidOutput }
#endif
                        let rows = try await models.rows(history[Int(range.lowerBound - origin)..<Int(range.upperBound - origin)])
                        failures.look(ok: true)
                        let match = phrase.best(rows)
#if HM_WAKE_PROBE
                        metrics.lookCPU += Double(clock() - cpu) / Double(CLOCKS_PER_SEC)
                        if let score = match?.hit.score { metrics.bestScore = max(score, metrics.bestScore ?? -.infinity) }
#endif
                        let elapsed = start.duration(to: .now).components
                        let ms = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
                        if times.count < 128 { times.append(ms) } else { times[looks % 128] = ms }
                        looks += 1
                        if let match, let event = WakeLooks.event(hit: match.hit, variant: match.variant, range: range,
                                                                  threshold: tuning.threshold, look: looks, lookMs: ms) {
                            if first == nil { first = event }
                            wakes += 1
                            gate.detected(at: end); schedule.end(); history.removeAll(keepingCapacity: true)
                        }
                    }
                    if step == .close { schedule.end() }
                } catch {
                    // No stale VAD context or look can cross an inference error. Keep the stream clock intact.
                    vadState = .initial(); gate.reset(); schedule.end(); history = []
                    if looking { failures.look(ok: false) } else { failures.gate(ok: false) }
#if HM_WAKE_PROBE
                    metrics.failures += 1
#endif
                }
            }
            return first
        }

        func spell(_ samples: [Float]) async throws -> String? {
            let size = VadManager.chunkSize, window = Int(WakeGate.samples(tuning.windowSeconds))
            var vad = VadStreamState.initial(), gate = WakeGate(tuning: tuning), began: Int?
            var end = 0
            for start in stride(from: 0, to: samples.count, by: size) {
                end = min(start + size, samples.count)
                var frame = Array(samples[start..<end])
                frame += [Float](repeating: 0, count: size - frame.count)
                let result = try await models.vad.processStreamingChunk(frame, state: vad)
                vad = result.state
                let step = gate.step(result.probability, from: Int64(start))
                if step == .open { began = max(0, start - tuning.prerollFrames * size) }
                if step == .close { break }
            }
            guard let began, end > began else { return nil }
            let rows = try await models.rows(samples[max(began, end - window)..<end])
            let text = WakeText.normalize(CtcPhrase.text(rows, vocabulary: models.vocab, blank: models.vocab.count))
            return WakePhraseCheck.problem(text, vocabulary: models.vocab, blank: models.vocab.count) == nil ? text : nil
        }
    }
}

/// One download at a time, whoever asks: the next one waits and then finds the files in place.
private actor WakeDownloads {
    private var last: Task<Void, Error>?

    func run(_ work: @escaping @Sendable () async throws -> Void) async throws {
        let task = Task { [last] in
            _ = await last?.result
            try Task.checkCancellation()
            try await work()
        }
        last = task
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}

private struct WakeModels {
    let vad: VadManager, mel: MLModel, encoder: MLModel, vocab: [Int: String]
    private static let ctcNames = [ModelNames.CTC.melSpectrogramPath, ModelNames.CTC.audioEncoderPath]
    private static func root(_ url: URL?) -> URL? {
        url ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Voice/WakeModels")
    }
    private static func ctc(_ root: URL) -> URL { root.appendingPathComponent("ctc/\(Repo.parakeetCtc110m.folderName)") }
    private static func vadBase(_ root: URL) -> URL { root.appendingPathComponent("vad/Models") }
    private static func vadURL(_ root: URL) -> URL { vadBase(root).appendingPathComponent("\(Repo.vad.folderName)/\(ModelNames.VAD.sileroVadFile)") }

    /// Whole models only. FluidAudio renames a file into place when all of it has arrived, so an interrupted download leaves
    /// a model's folder behind without its last files.
    static func installed(at url: URL?) -> Bool {
        guard let root = root(url) else { return false }
        let folders = ctcNames.map { ctc(root).appendingPathComponent($0) } + [vadURL(root)]
        let files = folders.flatMap { folder in ["coremldata.bin", "model.mil", "weights/weight.bin"].map { folder.appendingPathComponent($0) } }
        return (files + [ctc(root).appendingPathComponent(ModelNames.CTC.vocabularyPath)]).allSatisfy {
            FileManager.default.fileExists(atPath: $0.path)
        }
    }

    static func vocabulary(at url: URL?) throws -> [Int: String] {
        guard let root = root(url), installed(at: root) else { throw FluidWakeDetector.Failure.modelsMissing }
        let data = try Data(contentsOf: ctc(root).appendingPathComponent(ModelNames.CTC.vocabularyPath))
        let values = try JSONDecoder().decode([String: String].self, from: data)
        var vocab: [Int: String] = [:]
        for (key, value) in values { if let index = Int(key) { vocab[index] = value } }
        guard !vocab.isEmpty, (0..<vocab.count).allSatisfy({ vocab[$0] != nil }) else { throw FluidWakeDetector.Failure.invalidOutput }
        return vocab
    }

    static func download(at url: URL?, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard var root = root(url) else { throw FluidWakeDetector.Failure.modelsMissing }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if url == nil {
            var values = URLResourceValues(); values.isExcludedFromBackup = true; try root.setResourceValues(values)
        }
        let needed = FluidWakeDetector.downloadBytes + FluidWakeDetector.compiledBytes + 200 * 1_024 * 1_024
        let room = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if !installed(at: root), let free = room?.volumeAvailableCapacityForImportantUsage, free < needed { throw FluidWakeDetector.Failure.noRoom }
        progress(0)
        // Both calls load what they fetched, and fetch again what does not load.
        _ = try await VadManager(config: VadConfig(computeUnits: .cpuOnly), modelDirectory: vadBase(root).deletingLastPathComponent(),
                                 progressHandler: { progress(0.01 * share($0)) })
        _ = try await ModelHub.loadModels(.parakeetCtc110m, modelNames: ctcNames, directory: ctc(root).deletingLastPathComponent(),
                                          computeUnits: .cpuOnly, progressHandler: { progress(0.01 + 0.99 * share($0)) })
        progress(1)
    }

    /// FluidAudio gives the second half of its bar to loading, which takes seconds; here the download gets 95%.
    private static func share(_ update: DownloadProgress) -> Double {
        let half = min(1, max(0, update.fractionCompleted)) * 2
        return half <= 1 ? 0.95 * half : 0.95 + 0.05 * (half - 1)
    }

    static func load(at url: URL?) async throws -> Self {
        guard let root = root(url) else { throw FluidWakeDetector.Failure.modelsMissing }
        let vocab = try vocabulary(at: root)
        let config = MLModelConfiguration(); config.computeUnits = .cpuOnly
        // ModelHub installs these exact artifacts. Use its local loading equivalent here so corruption cannot
        // trigger ModelHub's implicit repair/download without the user's approval.
        let vadModel = try MLModel(contentsOf: vadURL(root), configuration: config)
        let models = Self(vad: VadManager(config: VadConfig(computeUnits: .cpuOnly), vadModel: vadModel),
                          mel: try MLModel(contentsOf: ctc(root).appendingPathComponent(ctcNames[0]), configuration: config),
                          encoder: try MLModel(contentsOf: ctc(root).appendingPathComponent(ctcNames[1]), configuration: config), vocab: vocab)
        // One run of each. `feed` cannot report an error, so a phone that cannot run the models has to say so here.
        _ = try await models.vad.processStreamingChunk([Float](repeating: 0, count: VadManager.chunkSize), state: .initial())
        _ = try await models.rows([Float](repeating: 0, count: Int(WakeLooks.rowSamples))[...])
        return models
    }

    func rows(_ samples: ArraySlice<Float>) async throws -> [[Float]] {
        let length = ASRConstants.maxModelSamples
        let audio = try MLMultiArray(shape: [NSNumber(value: length)], dataType: .float16)
        let input = audio.dataPointer.assumingMemoryBound(to: Float16.self)
        for index in 0..<length { input[index] = Float16(samples[samples.startIndex + index % samples.count]) }
        let features = try await mel.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": MLFeatureValue(multiArray: audio)]))
        guard let spectrum = features.featureValue(for: "melspectrogram_features") else { throw FluidWakeDetector.Failure.invalidOutput }
        let flag = try MLMultiArray(shape: [1, 1, 1, 1], dataType: .float16); flag[0] = 1
        let output = try await encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "melspectrogram_features": spectrum, "input_1": MLFeatureValue(multiArray: flag),
        ]))
        guard let raw = output.featureValue(for: "ctc_head_raw_output")?.multiArrayValue, raw.dataType == .float16,
              raw.shape.count == 4, raw.shape[1].intValue == vocab.count + 1 else { throw FluidWakeDetector.Failure.invalidOutput }
        // The scorer subtracts each row's maximum: raw logits and log-softmax produce the same differences.
        let symbols = raw.shape[1].intValue, hop = Int(WakeLooks.rowSamples)
        let frames = min(raw.shape[3].intValue, (samples.count + hop - 1) / hop)
        let s = raw.strides[1].intValue, f = raw.strides[3].intValue
        let source = raw.dataPointer.assumingMemoryBound(to: Float16.self)
        return (0..<frames).map { row in (0..<symbols).map { Float(source[$0 * s + row * f]) } }
    }
}
#endif
