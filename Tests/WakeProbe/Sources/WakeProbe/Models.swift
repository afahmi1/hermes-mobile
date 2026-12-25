import AVFoundation
import CoreML
import FluidAudio
import Foundation

let sampleRate = 16_000
/// The phone's tap hands the recognizer 100 ms at a time (as in Tests/VoiceEouProbe).
let tapSamples = 1_600

/// The models both candidates share, loaded the way the app loads them (App/Sources/Voice/Device/
/// FluidVoiceRecognizer.swift): FluidAudio 0.17.7, 160 ms chunks, end-of-utterance passed straight on.
enum Models {
    static func units(_ name: String) -> MLComputeUnits {
        switch name {
        case "ane": return .cpuAndNeuralEngine
        case "all": return .all
        default: return .cpuOnly
        }
    }

    static func vad(_ root: URL, _ units: MLComputeUnits) async throws -> VadManager {
        try await VadManager(config: VadConfig(computeUnits: units), modelDirectory: root.appendingPathComponent("vad"))
    }

    static func recognizer(_ root: URL, _ units: MLComputeUnits) async throws -> StreamingEouAsrManager {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        let asr = StreamingEouAsrManager(configuration: configuration, chunkSize: .ms160, eouDebounceMs: 0)
        try await asr.loadModels(to: root.appendingPathComponent("parakeet-eou"), configuration: configuration,
                                 progressHandler: nil)
        return asr
    }
}

func pcm(_ samples: ArraySlice<Float>) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false)!
    let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
    out.frameLength = AVAudioFrameCount(samples.count)
    samples.withUnsafeBufferPointer { out.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
    return out
}

/// CPU time of this process over all threads, in seconds: what a battery pays for, unlike elapsed time.
func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

/// Elapsed and CPU seconds spent in one stage.
struct Cost: Codable {
    var wall = 0.0
    var cpu = 0.0

    mutating func measure<T>(_ work: () throws -> T) rethrows -> T {
        let clock = ContinuousClock(), start = clock.now, cpuStart = cpuSeconds()
        defer { add(start.duration(to: clock.now), cpuSeconds() - cpuStart) }
        return try work()
    }

    private mutating func add(_ elapsed: Duration, _ seconds: Double) {
        wall += Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        cpu += seconds
    }

    mutating func measure<T>(_ work: () async throws -> T) async rethrows -> T {
        let clock = ContinuousClock(), start = clock.now, cpuStart = cpuSeconds()
        defer { add(start.duration(to: clock.now), cpuSeconds() - cpuStart) }
        return try await work()
    }
}
