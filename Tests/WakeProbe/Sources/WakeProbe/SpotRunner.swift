import CoreML
import FluidAudio
import Foundation
import WakeCore

/// The CTC model behind FluidAudio's keyword spotter, on the compute units asked for. `CtcModels.load` always asks for
/// the Neural Engine, which a backgrounded iPhone app may not use, so the pieces are loaded here and handed over.
enum Ctc {
    static func folder(_ root: URL) -> URL { root.appendingPathComponent("ctc").appendingPathComponent(Repo.parakeetCtc110m.folderName) }

    static func spotter(_ root: URL, _ units: MLComputeUnits) async throws -> CtcKeywordSpotter {
        let folder = folder(root)
        if !CtcModels.modelsExist(at: folder) { try await CtcModels.download(to: folder) }
        let names = ["MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc"]
        let models = try await ModelHub.loadModels(.parakeetCtc110m, modelNames: names, directory: folder.deletingLastPathComponent(),
                                                   computeUnits: units)
        let words = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: folder.appendingPathComponent("vocab.json")))
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        guard let mel = models[names[0]], let encoder = models[names[1]] else { throw ProbeError("CTC models missing") }
        return CtcKeywordSpotter(models: CtcModels(
            melSpectrogram: mel, encoder: encoder, configuration: configuration,
            vocabulary: Dictionary(uniqueKeysWithValues: words.compactMap { key, value in Int(key).map { ($0, value) } })))
    }

    /// The model takes 15 s at a time and evens out loudness over all of it, so what fills the rest of a short window
    /// changes the answer. "zero" is what FluidAudio does; "tile" repeats the window; "noise" is a quiet room.
    static func filled(_ samples: [Float], _ fill: String) -> [Float] {
        let count = ASRConstants.maxModelSamples
        guard samples.count < count, !samples.isEmpty else { return samples }
        switch fill {
        case "tile": return (0..<count).map { samples[$0 % samples.count] }
        case "noise": return samples + (samples.count..<count).map { _ in Float.random(in: -0.001...0.001) }
        default: return samples + [Float](repeating: 0, count: count - samples.count)
        }
    }

    static func tokenizer(_ root: URL) async throws -> CtcTokenizer { try await CtcTokenizer.load(from: folder(root)) }
}

/// The best place for one term in one window: FluidAudio's score (mean log-probability per token along the best path)
/// and the same frames' score when the model may say anything, both as sums, so other ratios can be tried later.
struct Spot: Codable {
    var term: Int
    var score: Float
    var startMs: Int
    var endMs: Int
    var tokens: Int
    /// Log-probability of the model's own favourite symbols over those frames, summed.
    var free: Float
    var frames: Int
}

struct Look: Codable {
    var ms: Int
    var spots: [Spot]
}

struct SpotLog: Codable {
    var id: String
    var ms: Int
    var openMs: [Int] = []
    var looks: [Look] = []
    var heardMs = 0
    var vadCost = Cost()
    var ctcCost = Cost()
}

/// Candidate B: voice activity on everything; while the gate is open, the last `window` of speech through the CTC
/// model every `hop`.
final class SpotRunner {
    let vad: VadManager
    let spotter: CtcKeywordSpotter
    let settings: WakeGate.Settings
    let window: Int
    let hop: Int
    let fill: String

    init(vad: VadManager, spotter: CtcKeywordSpotter, settings: WakeGate.Settings, windowMs: Int, hopMs: Int, fill: String) {
        self.fill = fill
        self.vad = vad
        self.spotter = spotter
        self.settings = settings
        window = windowMs * 16
        hop = hopMs * 16
    }

    func run(id: String, samples: [Float], terms: CustomVocabularyContext) async throws -> SpotLog {
        var out = SpotLog(id: id, ms: samples.count / 16)
        var gate = WakeGate(settings)
        var state = await vad.makeStreamState()
        var arrived = 0, judged = 0, begin = 0, next = 0

        func look() async throws {
            let from = max(begin, arrived - window)
            let audio = Array(samples[from..<arrived])
            let result = try await out.ctcCost.measure {
                try await spotter.spotKeywordsWithLogProbs(audioSamples: Ctc.filled(audio, fill), customVocabulary: terms)
            }
            let frameMs = result.frameDuration * 1_000
            var best: [Int: Spot] = [:]
            for found in result.detections {
                guard Double(found.startFrame) * frameMs < Double(audio.count) / 16 else { continue }
                guard let term = terms.terms.firstIndex(where: { $0.text == found.term.text && $0.ctcTokenIds == found.term.ctcTokenIds }),
                      best[term].map({ $0.score < found.score }) ?? true else { continue }
                let frames = result.logProbs[found.startFrame..<max(found.startFrame, min(found.endFrame, result.logProbs.count))]
                best[term] = Spot(term: term, score: found.score, startMs: from / 16 + Int(Double(found.startFrame) * frameMs),
                                  endMs: from / 16 + Int(Double(found.endFrame) * frameMs), tokens: found.term.ctcTokenIds?.count ?? 0,
                                  free: frames.reduce(0) { $0 + ($1.max() ?? 0) }, frames: frames.count)
            }
            out.looks.append(Look(ms: arrived / 16, spots: best.values.sorted { $0.term < $1.term }))
            out.heardMs += audio.count / 16
            next = arrived + hop
        }

        while arrived < samples.count {
            arrived = min(arrived + tapSamples, samples.count)
            while arrived - judged >= VadManager.chunkSize {
                let frame = Array(samples[judged..<(judged + VadManager.chunkSize)])
                let result = try await out.vadCost.measure { try await vad.processStreamingChunk(frame, state: state) }
                state = result.state
                switch gate.step(result.probability) {
                case .idle, .skip, .feed: break
                case .open:
                    begin = max(0, judged - settings.preRollFrames * VadManager.chunkSize)
                    next = begin + hop * 2
                    out.openMs.append(arrived / 16)
                case .close: try await look()
                }
                judged += VadManager.chunkSize
            }
            if gate.isOpen, arrived >= next { try await look() }
        }
        if gate.isOpen { try await look() }
        return out
    }
}
