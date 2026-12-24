import CoreML
import FluidAudio
import Foundation

/// The voice print of the first 1.5 s of every phrase, for the question whether a speaker check is worth having.
struct VoicePrint: Codable {
    var id: String
    var values: [Float]
    var ms: Int
    var cost: Cost
}

func speakers(_ options: Options) async throws {
    let root = options.url("models").appendingPathComponent("speaker"), corpus = options.url("corpus")
    let folder = root.appendingPathComponent(Repo.campPlus.folderName)
    if !CampPlusModels.modelsExist(at: folder) { try await ModelHub.download(.campPlus, to: root) }
    let configuration = MLModelConfiguration()
    configuration.computeUnits = .cpuOnly
    func load(_ name: String) throws -> MLModel { try MLModel(contentsOf: folder.appendingPathComponent(name + ".mlmodelc"), configuration: configuration) }
    let embedder = CampPlusEmbedder(models: CampPlusModels(preprocessor: try load("CamPlusPreprocessor"), model: try load("CamPlusPlus")))
    let out = try LineWriter(options.url("out"))
    for clip in try options.clips(corpus) {
        guard let start = clip.startMs, let end = clip.endMs else { continue }
        let samples = try readClip(corpus, clip)
        let segment = Array(samples[(start * 16)..<min(samples.count, min(end, start + 1_500) * 16)])
        // The model takes half a second at least.
        guard segment.count >= 8_000 else { continue }
        var cost = Cost()
        let values = try await cost.measure { try await embedder.embed(audio: segment) }
        try out.write(VoicePrint(id: clip.id, values: values, ms: segment.count / 16, cost: cost))
    }
}
