import Accelerate
import CoreML
import FluidAudio
import Foundation

/// The same two CTC models without FluidAudio's element-by-element array copies: samples in, log-probabilities out,
/// ready for FluidAudio's own `spotKeywordsFromLogProbs`. Same numbers, less work around the model.
final class CtcDirect {
    static let samples = ASRConstants.maxModelSamples
    private let mel: MLModel
    private let encoder: MLModel
    private let audio: MLMultiArray
    private let flag: MLMultiArray
    private(set) var melCost = Cost()
    private(set) var encoderCost = Cost()

    init(mel: MLModel, encoder: MLModel) throws {
        self.mel = mel
        self.encoder = encoder
        audio = try MLMultiArray(shape: [NSNumber(value: Self.samples)], dataType: .float16)
        flag = try MLMultiArray(shape: [1, 1, 1, 1], dataType: .float16)
        flag[0] = 1
    }

    /// `samples` must fill the model's 15 s (see `Ctc.filled`). One row per 80 ms, one column per symbol.
    func logProbs(_ samples: [Float]) async throws -> [[Float]] {
        precondition(samples.count == Self.samples)
        let input = audio.dataPointer.assumingMemoryBound(to: Float16.self)
        for index in 0..<Self.samples { input[index] = Float16(samples[index]) }
        let features = try await melCost.measure {
            try await mel.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": MLFeatureValue(multiArray: audio)]))
        }
        guard let spectrum = features.featureValue(for: "melspectrogram_features") else { throw ProbeError("no spectrum") }
        let output = try await encoderCost.measure {
            try await encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "melspectrogram_features": spectrum, "input_1": MLFeatureValue(multiArray: flag),
            ]))
        }
        guard let raw = output.featureValue(for: "ctc_head_raw_output")?.multiArrayValue, raw.dataType == .float16 else {
            throw ProbeError("no CTC output")
        }
        // [1, symbols, 1, frames], possibly with padding between rows.
        let symbols = raw.shape[1].intValue, frames = raw.shape[3].intValue
        let symbolStride = raw.strides[1].intValue, frameStride = raw.strides[3].intValue
        let from = raw.dataPointer.assumingMemoryBound(to: Float16.self)
        var rows: [[Float]] = []
        rows.reserveCapacity(frames)
        var exponentials = [Float](repeating: 0, count: symbols)
        for frame in 0..<frames {
            var row = [Float](repeating: 0, count: symbols)
            for symbol in 0..<symbols { row[symbol] = Float(from[symbol * symbolStride + frame * frameStride]) }
            var down = -(vDSP.maximum(row))
            vDSP_vsadd(row, 1, &down, &row, 1, vDSP_Length(symbols))
            vForce.exp(row, result: &exponentials)
            var total = -log(vDSP.sum(exponentials))
            vDSP_vsadd(row, 1, &total, &row, 1, vDSP_Length(symbols))
            rows.append(row)
        }
        return rows
    }
}
