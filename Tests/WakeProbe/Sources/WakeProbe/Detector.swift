import FluidAudio
import Foundation
import WakeCore

/// One wake, at the audio time the detector knew it.
struct WakeLine: Codable {
    var phrase: String
    /// Whose enrollment the phrase was armed with, if any.
    var enrolled: String?
    var ms: Int
    var score: Float
    var startMs: Int
    var endMs: Int
    /// What the app's recognizer makes of the audio after the phrase, when asked for.
    var rest: String?
}

struct DetectLog: Codable {
    var id: String
    var ms: Int
    var wakes: [WakeLine] = []
    /// What the recognizer makes of the audio after the true end of the phrase: the best the hand-over could do.
    var control: String?
    /// Runs of the phrase model, and the audio the gate was open for.
    var looks = 0
    var openMs = 0
    var vadCost = Cost()
    var ctcCost = Cost()
    var scoreCost = Cost()
}

/// The recommended detector as the app would run it, live: voice activity on every frame, the phrase model only when
/// `WakeLooks` says so, `CtcPhrase` for the decision, a cooldown after each wake. Phrases are armed one by one; on the
/// same audio they share the model's output, which is the same whichever phrase is asked about.
final class Detector {
    struct Phrase {
        let phrase: WakePhrase
        var enrolled: String?
    }

    private struct Armed {
        let phrase: Phrase
        var gate: WakeGate
        var looks: WakeLooks
        var began = 0
    }

    let vad: VadManager
    let ctc: CtcDirect
    let gate: WakeGate.Settings
    let looks: WakeLooks.Settings
    /// For the command after the phrase; nil skips it.
    let recognizer: StreamingEouAsrManager?
    /// Audio from before the found end of the phrase that the recognizer gets as a run-up.
    let runUpMs: Int

    init(vad: VadManager, ctc: CtcDirect, gate: WakeGate.Settings, looks: WakeLooks.Settings,
         recognizer: StreamingEouAsrManager?, runUpMs: Int) {
        self.vad = vad
        self.ctc = ctc
        self.gate = gate
        self.looks = looks
        self.recognizer = recognizer
        self.runUpMs = runUpMs
    }

    func run(id: String, samples: [Float], phrases: [Phrase]) async throws -> DetectLog {
        var out = DetectLog(id: id, ms: samples.count / 16)
        var armed = phrases.map { Armed(phrase: $0, gate: WakeGate(gate), looks: WakeLooks(looks)) }
        var state = await vad.makeStreamState()
        var arrived = 0, judged = 0
        while arrived < samples.count {
            arrived = min(arrived + tapSamples, samples.count)
            let now = arrived / 16
            var closing = Set<Int>()
            while arrived - judged >= VadManager.chunkSize {
                let frame = Array(samples[judged..<(judged + VadManager.chunkSize)])
                let result = try await out.vadCost.measure { try await vad.processStreamingChunk(frame, state: state) }
                state = result.state
                if armed.first?.gate.isOpen == true { out.openMs += VadManager.chunkSize / 16 }
                for index in armed.indices {
                    switch armed[index].gate.step(result.probability) {
                    case .open:
                        armed[index].began = max(0, judged - gate.preRollFrames * VadManager.chunkSize) / 16
                        armed[index].looks.begin(atMs: armed[index].began)
                    case .close: closing.insert(index)
                    case .idle, .feed, .skip: break
                    }
                }
                judged += VadManager.chunkSize
            }
            // Phrases that want the same stretch of audio share one run of the model.
            var heard: [Range<Int>: [[Float]]] = [:]
            for index in armed.indices {
                defer { if closing.contains(index) { armed[index].looks.end() } }
                guard let range = armed[index].looks.due(atMs: now, last: closing.contains(index)) else { continue }
                let audio = Array(samples[(range.lowerBound * 16)..<min(range.upperBound * 16, samples.count)])
                if heard[range] == nil {
                    let rows = try await out.ctcCost.measure { try await ctc.logProbs(Ctc.filled(audio, "tile")) }
                    heard[range] = Array(rows.prefix((audio.count + 1_279) / 1_280))
                    out.looks += 1
                }
                let rows = heard[range]!
                let hit = out.scoreCost.measure { armed[index].phrase.phrase.best(rows) }
                guard let wake = armed[index].looks.judge(hit, lookedFromMs: range.lowerBound) else { continue }
                armed[index].gate.detected()
                armed[index].looks.end()
                out.wakes.append(WakeLine(phrase: armed[index].phrase.phrase.typed, enrolled: armed[index].phrase.enrolled, ms: now, score: wake.score,
                                          startMs: wake.startMs, endMs: wake.endMs, rest: try await rest(samples, from: wake.endMs)))
            }
        }
        return out
    }

    /// What the model writes for a recording of the phrase alone, for enrollment: the last `windowMs` before the gate
    /// closes behind it.
    func heard(_ samples: [Float], vocabulary: [Int: String]) async throws -> String? {
        var gate = WakeGate(gate), state = await vad.makeStreamState(), began = 0
        for start in stride(from: 0, through: samples.count - VadManager.chunkSize, by: VadManager.chunkSize) {
            let end = start + VadManager.chunkSize
            let result = try await vad.processStreamingChunk(Array(samples[start..<end]), state: state)
            state = result.state
            let step = gate.step(result.probability)
            if step == .open { began = max(0, start - self.gate.preRollFrames * VadManager.chunkSize) }
            guard step == .close else { continue }
            let audio = Array(samples[max(began, end - looks.windowMs * 16)..<end])
            let rows = try await ctc.logProbs(Ctc.filled(audio, "tile")).prefix((audio.count + 1_279) / 1_280)
            return CtcPhrase.text(Array(rows), vocabulary: vocabulary, blank: vocabulary.count)
        }
        return nil
    }

    /// The command said in the same breath: the kept audio from just before the end of the phrase, then whatever
    /// follows, until the recognizer hears the end of the utterance.
    func rest(_ samples: [Float], from endMs: Int) async throws -> String? {
        guard let recognizer else { return nil }
        await recognizer.reset()
        let from = max(0, (endMs - runUpMs) * 16), until = min(samples.count, from + 8 * sampleRate)
        for start in stride(from: from, to: until, by: tapSamples) {
            _ = try await recognizer.process(audioBuffer: pcm(samples[start..<min(start + tapSamples, until)]))
        }
        return try await recognizer.finish().trimmingCharacters(in: .whitespacesAndNewlines)
    }
}