import FluidAudio
import Foundation
import WakeCore

/// One clip of the corpus, as Corpus/build.py writes it (one JSON object per line). Times are in the clip's own audio.
struct Clip: Codable {
    var id: String
    var path: String
    /// positive, enroll, near, speech, music, noise, silence
    var kind: String
    var phrase: String?
    var voice: String?
    var rate: Int?
    var condition: String?
    /// What follows the phrase in the same breath, if anything.
    var command: String?
    var text: String?
    var startMs: Int?
    var phraseEndMs: Int?
    var endMs: Int?
}

/// Something the recognizer said, at the audio time that had been fed when it said it.
struct Heard: Codable {
    var ms: Int
    var kind: String  // partial, eou, final
    var text: String
}

/// One stretch of audio the gate let through.
struct Utterance: Codable {
    var openMs: Int
    var closeMs = 0
    var heard: [Heard] = []
}

/// What happened on one clip, enough to score any matcher setting later without running a model again.
struct AsrLog: Codable {
    var id: String
    var ms: Int
    var vad: [Float] = []
    var utterances: [Utterance] = []
    /// Audio the recognizer was given.
    var heardMs = 0
    var vadCost = Cost()
    var asrCost = Cost()
}

/// Collects the recognizer's callbacks, which arrive on its own actor.
final class HeardLog: @unchecked Sendable {
    private let lock = NSLock()
    private var ms = 0
    private var items: [Heard] = []
    func at(_ value: Int) { lock.withLock { ms = value } }
    func add(_ kind: String, _ text: String) { lock.withLock { items.append(Heard(ms: ms, kind: kind, text: text)) } }
    func take() -> [Heard] { lock.withLock { defer { items = [] }; return items } }
}

/// Candidate A's first two stages: voice activity on everything, the app's recognizer on what the gate lets through.
final class AsrRunner {
    let vad: VadManager
    let asr: StreamingEouAsrManager
    let settings: WakeGate.Settings
    /// Multiplies what the recognizer hears, not what voice activity hears.
    let gain: Float
    private let log = HeardLog()

    init(vad: VadManager, asr: StreamingEouAsrManager, settings: WakeGate.Settings, gain: Float = 1) async {
        self.vad = vad
        self.asr = asr
        self.settings = settings
        self.gain = gain
        let log = self.log
        await asr.setPartialCallback { log.add("partial", $0) }
        await asr.setEouCallback { log.add("eou", $0) }
    }

    func run(id: String, samples: [Float]) async throws -> AsrLog {
        var out = AsrLog(id: id, ms: samples.count / 16)
        var gate = WakeGate(settings)
        var state = await vad.makeStreamState()
        var arrived = 0, judged = 0, fed = 0
        await asr.reset()

        func feed(upTo end: Int) async throws {
            guard end > fed else { return }
            log.at(arrived / 16)
            out.heardMs += (end - fed) / 16
            let slice = samples[fed..<end].map { $0 * gain }[...]
            _ = try await out.asrCost.measure { try await asr.process(audioBuffer: pcm(slice)) }
            fed = end
        }
        func finish() async throws {
            let text = try await out.asrCost.measure { try await asr.finish() }
            await asr.reset()
            log.add("final", text.trimmingCharacters(in: .whitespacesAndNewlines))
            out.utterances[out.utterances.count - 1].heard = log.take()
            out.utterances[out.utterances.count - 1].closeMs = arrived / 16
        }

        while arrived < samples.count {
            arrived = min(arrived + tapSamples, samples.count)
            while arrived - judged >= VadManager.chunkSize {
                let frame = Array(samples[judged..<(judged + VadManager.chunkSize)])
                let result = try await out.vadCost.measure { try await vad.processStreamingChunk(frame, state: state) }
                state = result.state
                out.vad.append((result.probability * 1_000).rounded() / 1_000)
                switch gate.step(result.probability) {
                case .idle, .skip, .feed: break
                case .open:
                    // Never back into audio an earlier utterance already had.
                    fed = max(fed, judged - settings.preRollFrames * VadManager.chunkSize)
                    out.utterances.append(Utterance(openMs: arrived / 16))
                case .close:
                    try await feed(upTo: arrived)
                    try await finish()
                }
                judged += VadManager.chunkSize
            }
            // Once the gate is open the recognizer hears each tap buffer as it arrives, not a frame later.
            if gate.isOpen { try await feed(upTo: arrived) }
        }
        if gate.isOpen { try await finish() }
        return out
    }
}
