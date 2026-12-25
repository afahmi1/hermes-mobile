import AVFoundation
import FluidAudio
import Foundation

/// A line for the speech maker, and what it gives back. The voices are the ones `say` uses; AVSpeechSynthesizer is
/// used instead of `say` because it also reports where each word starts, which `say` cannot.
struct SpeakLine: Codable {
    var id: String
    var path: String
    var text: String
    var voice: String
    var rate: Float
    var pitch: Float
    /// Filled in on the way out: length of the file, and the start of each word in it.
    var ms: Int?
    var wordMs: [Int]?
}

@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var finished: CheckedContinuation<Void, Never>?
    private let converter = AudioConverter()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    static func voice(_ identifier: String) -> AVSpeechSynthesisVoice? {
        AVSpeechSynthesisVoice.speechVoices().first { $0.identifier == identifier }
    }

    /// 16 kHz mono samples and the sample at which each word starts.
    func speak(_ line: SpeakLine) async throws -> (samples: [Float], words: [Int]) {
        guard let voice = Self.voice(line.voice) else { throw ProbeError("voice \(line.voice) is not installed") }
        let utterance = AVSpeechUtterance(string: line.text)
        utterance.voice = voice
        utterance.rate = line.rate
        utterance.pitchMultiplier = line.pitch
        let take = Take()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            finished = continuation
            synthesizer.write(utterance, toBufferCallback: { buffer in
                if let buffer = buffer as? AVAudioPCMBuffer, buffer.frameLength > 0 { take.add(buffer) }
            }, toMarkerCallback: { markers in
                for marker in markers where marker.mark == .word { take.word(at: Int(marker.byteSampleOffset)) }
            })
        }
        guard let whole = take.joined() else { throw ProbeError("no audio for \(line.id)") }
        let samples = try converter.resampleBuffer(whole)
        // Marker offsets are bytes of 32-bit samples at the voice's own rate.
        let scale = Double(sampleRate) / whole.format.sampleRate / 4
        return (samples, take.words.map { Int(Double($0) * scale) })
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.finished?.resume()
            self.finished = nil
        }
    }
}

private final class Take: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers: [AVAudioPCMBuffer] = []
    private var marks: [Int] = []
    var words: [Int] { lock.withLock { marks } }

    func word(at offset: Int) { lock.withLock { marks.append(offset) } }

    func add(_ buffer: AVAudioPCMBuffer) {
        // The synthesizer may reuse its buffer, so keep a copy.
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return }
        copy.frameLength = buffer.frameLength
        let from = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let to = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (source, target) in zip(from, to) { memcpy(target.mData, source.mData, Int(min(source.mDataByteSize, target.mDataByteSize))) }
        lock.withLock { buffers.append(copy) }
    }

    func joined() -> AVAudioPCMBuffer? {
        let parts = lock.withLock { buffers }
        guard let format = parts.first?.format,
              let whole = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: parts.reduce(0) { $0 + $1.frameLength }) else { return nil }
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        for part in parts {
            let from = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: part.audioBufferList))
            let to = UnsafeMutableAudioBufferListPointer(whole.mutableAudioBufferList)
            for (source, target) in zip(from, to) {
                memcpy(target.mData!.advanced(by: Int(whole.frameLength) * bytesPerFrame), source.mData, Int(part.frameLength) * bytesPerFrame)
            }
            whole.frameLength += part.frameLength
        }
        return whole
    }
}

struct ProbeError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// Speaks every line of a JSON-lines file into 16-bit WAV files and writes the lines back with their timings.
func speakAll(_ lines: [SpeakLine], root: URL) async throws -> [SpeakLine] {
    let speaker = await Speaker()
    var out: [SpeakLine] = []
    for var line in lines {
        let (samples, words) = try await speaker.speak(line)
        let url = root.appendingPathComponent(line.path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeWav(samples, to: url)
        line.ms = samples.count / 16
        line.wordMs = words.map { $0 / 16 }
        out.append(line)
    }
    return out
}

func writeWav(_ samples: [Float], to url: URL) throws {
    var data = Data()
    func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    data.append(contentsOf: Array("RIFF".utf8)); add(UInt32(36 + samples.count * 2)); data.append(contentsOf: Array("WAVEfmt ".utf8))
    add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(UInt32(sampleRate)); add(UInt32(sampleRate * 2)); add(UInt16(2)); add(UInt16(16))
    data.append(contentsOf: Array("data".utf8)); add(UInt32(samples.count * 2))
    for sample in samples { add(Int16(max(-32_768, min(32_767, (sample * 32_767).rounded())))) }
    try data.write(to: url)
}
