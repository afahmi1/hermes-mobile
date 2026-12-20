import AVFoundation
import CoreML
import FluidAudio
import Foundation

// Usage: EouProbe <models dir> <clips dir> <debounce ms>
// Clips are made with `say` (see run.sh). Each scenario is a list of pieces: silence (ms), a clip, or noise (ms).
// Audio goes in as 100 ms buffers, as the phone's tap would feed it. Positions are in audio time (ms fed).

final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var fedSamples = 0
    private var lines: [(Int, String)] = []
    func fed(_ n: Int) { lock.withLock { fedSamples += n } }
    func note(_ text: String) { lock.withLock { lines.append((fedSamples / 16, text)) } }
    func take() -> [(Int, String)] { lock.withLock { defer { lines = []; fedSamples = 0 }; return lines } }
}

enum Piece { case silence(Int), clip(String), noise(Int) }

func buffer(_ samples: ArraySlice<Float>) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
    out.frameLength = AVAudioFrameCount(samples.count)
    samples.withUnsafeBufferPointer { out.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
    return out
}

/// First and last sample above the clip's speech level, so leading and trailing quiet in the file is not speech.
func trimmed(_ samples: [Float]) -> [Float] {
    let peak = samples.map(abs).max() ?? 0
    let floor = max(0.01, peak * 0.03)
    guard let first = samples.firstIndex(where: { abs($0) > floor }),
          let last = samples.lastIndex(where: { abs($0) > floor }) else { return samples }
    return Array(samples[first...last])
}

let arguments = CommandLine.arguments
guard arguments.count == 4, let debounce = Int(arguments[3]) else {
    print("usage: EouProbe <models dir> <clips dir> <debounce ms>")
    exit(2)
}
let models = URL(fileURLWithPath: arguments[1]), clips = URL(fileURLWithPath: arguments[2])
let converter = AudioConverter()
func clip(_ name: String) throws -> [Float] {
    trimmed(try converter.resampleAudioFile(path: clips.appendingPathComponent(name + ".aiff").path))
}

let scenarios: [(String, [Piece])] = [
    ("question", [.silence(1_500), .clip("question"), .silence(3_000)]),
    ("command", [.silence(1_500), .clip("command"), .silence(3_000)]),
    ("statement", [.silence(1_500), .clip("statement"), .silence(3_000)]),
    ("pause-700", [.silence(1_000), .clip("part1"), .silence(700), .clip("part2"), .silence(3_000)]),
    ("pause-1500", [.silence(1_000), .clip("part1"), .silence(1_500), .clip("part2"), .silence(3_000)]),
    ("trailing", [.silence(1_000), .clip("trailing"), .silence(3_000)]),
    ("silence-only", [.silence(6_000)]),
    ("noise-only", [.noise(6_000)]),
    ("two-no-reset", [.silence(1_000), .clip("question"), .silence(2_500), .clip("command"), .silence(3_000)]),
]

let configuration = MLModelConfiguration()
configuration.computeUnits = .cpuOnly
let asr = StreamingEouAsrManager(configuration: configuration, chunkSize: .ms160, eouDebounceMs: debounce)
try await asr.loadModels(to: models, configuration: configuration, progressHandler: nil)
let log = Log()
await asr.setPartialCallback { text in log.note("partial \"\(text)\"") }
await asr.setEouCallback { text in log.note("EOU \"\(text)\"") }

print("debounce \(debounce) ms, chunk 160 ms, cpuOnly")
var generator = SystemRandomNumberGenerator()
for (name, pieces) in scenarios {
    var samples: [Float] = []
    var marks: [String] = []
    for piece in pieces {
        switch piece {
        case .silence(let ms): samples += [Float](repeating: 0, count: ms * 16)
        case .noise(let ms): samples += (0..<(ms * 16)).map { _ in Float.random(in: -0.02...0.02, using: &generator) }
        case .clip(let file):
            let speech = try clip(file)
            marks.append("\(file) \(samples.count / 16)-\((samples.count + speech.count) / 16)")
            samples += speech
        }
    }
    let started = Date()
    var index = 0
    while index < samples.count {
        let end = min(index + 1_600, samples.count)
        log.fed(end - index)
        _ = try await asr.process(audioBuffer: buffer(samples[index..<end]))
        index = end
    }
    let latched = await asr.eouDetected
    let final = try await asr.finish()
    await asr.reset()
    let wall = Date().timeIntervalSince(started)
    print("\n== \(name): \(samples.count / 16) ms of audio in \(String(format: "%.1f", wall)) s; speech at [\(marks.joined(separator: ", "))] ms")
    for (at, text) in log.take() { print(String(format: "  %6d ms  %@", at, text)) }
    print("  final \"\(final)\"  eouDetected at end: \(latched)")
}
