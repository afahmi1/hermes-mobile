import CoreML
import FluidAudio
import Foundation
import WakeCore

/// The CTC model behind FluidAudio's keyword spotter, on the compute units asked for. `CtcModels.load` always asks for
/// the Neural Engine, which a backgrounded iPhone app may not use and which returned nonsense on this Mac, so the
/// pieces are loaded here.
enum Ctc {
    static func folder(_ root: URL) -> URL { root.appendingPathComponent("ctc").appendingPathComponent(Repo.parakeetCtc110m.folderName) }

    static func models(_ root: URL, _ units: MLComputeUnits) async throws -> (mel: MLModel, encoder: MLModel) {
        let folder = folder(root)
        if !CtcModels.modelsExist(at: folder) { try await CtcModels.download(to: folder) }
        let names = ["MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc"]
        let models = try await ModelHub.loadModels(.parakeetCtc110m, modelNames: names, directory: folder.deletingLastPathComponent(),
                                                   computeUnits: units)
        guard let mel = models[names[0]], let encoder = models[names[1]] else { throw ProbeError("CTC models missing") }
        return (mel, encoder)
    }

    static func spotter(_ root: URL, _ units: MLComputeUnits) async throws -> CtcKeywordSpotter {
        let (mel, encoder) = try await models(root, units)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        return CtcKeywordSpotter(models: CtcModels(melSpectrogram: mel, encoder: encoder, configuration: configuration,
                                                   vocabulary: try vocabulary(root)))
    }

    /// Symbol by number. The blank is one past the last.
    static func vocabulary(_ root: URL) throws -> [Int: String] {
        let words = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: folder(root).appendingPathComponent("vocab.json")))
        return Dictionary(uniqueKeysWithValues: words.compactMap { key, value in Int(key).map { ($0, value) } })
    }

    static func tokenizer(_ root: URL) async throws -> CtcTokenizer {
        if !CtcModels.modelsExist(at: folder(root)) { try await CtcModels.download(to: folder(root)) }
        return try await CtcTokenizer.load(from: folder(root))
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
}

/// One run of the CTC model: what it was given and where its output went.
struct Look: Codable {
    /// Audio time when it ran, and the start of the audio it was given.
    var ms: Int
    var fromMs: Int
    /// First row in the .f16 file and number of rows. A row is 80 ms by 1025 symbols, natural logs.
    var row: Int
    var rows: Int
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

/// Candidate B's models: voice activity on everything; while the gate is open, the last `window` of speech through
/// the CTC model every `hop`. The output is stored, so any phrase, threshold and scoring can be tried on it later.
final class SpotRunner {
    static let symbols = 1_025
    let vad: VadManager
    let ctc: CtcDirect
    let settings: WakeGate.Settings
    let window: Int
    let hop: Int
    let fill: String
    private let store: FileHandle
    private var rows = 0

    init(vad: VadManager, ctc: CtcDirect, settings: WakeGate.Settings, windowMs: Int, hopMs: Int, fill: String, store: URL) throws {
        self.vad = vad
        self.ctc = ctc
        self.settings = settings
        window = windowMs * 16
        hop = hopMs * 16
        self.fill = fill
        try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: store.path, contents: nil)
        self.store = try FileHandle(forWritingTo: store)
    }

    func run(id: String, samples: [Float]) async throws -> SpotLog {
        var out = SpotLog(id: id, ms: samples.count / 16)
        var gate = WakeGate(settings)
        var state = await vad.makeStreamState()
        var arrived = 0, judged = 0, begin = 0, next = 0

        func look() async throws {
            let from = max(begin, arrived - window)
            let audio = Array(samples[from..<arrived])
            let all = try await out.ctcCost.measure { try await ctc.logProbs(Ctc.filled(audio, fill)) }
            let kept = all.prefix((audio.count + 1_279) / 1_280)
            var half = [Float16]()
            half.reserveCapacity(kept.count * Self.symbols)
            for row in kept { for value in row { half.append(Float16(max(value, -1_000))) } }
            try half.withUnsafeBytes { try store.write(contentsOf: Data($0)) }
            out.looks.append(Look(ms: arrived / 16, fromMs: from / 16, row: rows, rows: kept.count))
            rows += kept.count
            next = arrived + hop
        }

        while arrived < samples.count {
            arrived = min(arrived + tapSamples, samples.count)
            var open = false
            while arrived - judged >= VadManager.chunkSize {
                let frame = Array(samples[judged..<(judged + VadManager.chunkSize)])
                let result = try await out.vadCost.measure { try await vad.processStreamingChunk(frame, state: state) }
                state = result.state
                if gate.isOpen { out.heardMs += VadManager.chunkSize / 16 }
                switch gate.step(result.probability) {
                case .idle, .skip, .feed: break
                case .open:
                    begin = max(0, judged - settings.preRollFrames * VadManager.chunkSize)
                    next = begin + 2 * hop
                    out.heardMs += (arrived - begin) / 16
                    out.openMs.append(arrived / 16)
                case .close: open = true
                }
                judged += VadManager.chunkSize
            }
            if open || (gate.isOpen && arrived >= next) { try await look() }
        }
        if gate.isOpen { try await look() }
        return out
    }
}
