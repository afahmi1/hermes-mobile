import Foundation

private struct Sentence: Decodable { let stream: String, startMs: Int, endMs: Int }

extension AppProbe {
    /// The case the tail is for: he is talking, says the phrase and stops to wait for the answer. Built from a piece of
    /// read speech, then a phrase that wakes on its own, at the same loudness, then silence.
    func afterTalk(_ clean: [Clip]) async throws {
        let long = try Self.read(Sentence.self, root.appendingPathComponent("corpus/sentences.jsonl")).filter { $0.endMs - $0.startMs >= 9_000 }
        let streams = Dictionary(uniqueKeysWithValues: clips.filter { $0.kind == "speech" }.map { ($0.id, $0) })
        let voices = Self.enrolledVoices.union(["Tessa", "Rishi"])  // the voices made from recordings
        func rms(_ samples: ArraySlice<Float>) -> Float { (samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, samples.count))).squareRoot() }
        var pieces = 0, looks = 0, wakes = 0, elsewhere = 0, alone = 0, delays: [Double] = [], loaded: (id: String, pcm: [Float]) = ("", [])
        for clip in clean where voices.contains(clip.voice ?? "") && clip.id.contains(".alone.") {
            let pcm = try audio(clip)
            guard try await replay(clip.id, pcm, armed: [clip.phrase!]).wakes > 0 else { continue }
            alone += 1
            let said = pcm[((clip.startMs! - 40) * 16)..<min((clip.phraseEndMs! + 60) * 16, pcm.count)]
            for leadMs in [3_500, 4_250, 5_000, 5_750, 6_500] {
                let sentence = long[(pieces * 37) % long.count]
                pieces += 1
                if loaded.id != sentence.stream { loaded = (sentence.stream, try audio(streams[sentence.stream]!)) }
                let from = (sentence.startMs + 600) * 16, talk = loaded.pcm[from..<(from + leadMs * 16)], gain = rms(talk) / max(1e-6, rms(said))
                let before = [Float](repeating: 0, count: 16_000) + talk + [Float](repeating: 0, count: 2_400) + said.map { $0 * gain }
                var row = try await replay("\(clip.id)+\(leadMs)", before + [Float](repeating: 0, count: 40_000), armed: [clip.phrase!])
                looks += row.looks
                if let end = row.firstEnd {
                    row.errorMs = Double(end - Int64(before.count)) / 16
                    if abs(row.errorMs!) <= 700 { wakes += 1; delays.append(Double(row.firstFeedEnd! - before.count) / 16) } else { elsewhere += 1 }
                }
                try write(row)
            }
        }
        guard pieces >= 60, !delays.isEmpty else { throw AppProbeError("too few streams") }
        print("after-talk n=\(pieces) phrases_that_wake_alone=\(alone) wakes=\(wakes) wakes_elsewhere=\(elsewhere) looks=\(looks) delay_p50_ms=\(Self.percentile(delays, 0.5))")
    }
}
