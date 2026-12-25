import Foundation

/// One teaching take on the Mac: what the screen would have been given for it. The raw rows hold spellings of `say`
/// voices and of public-domain readers, nobody else's.
struct TeachTake: Codable {
    /// `say`: a wake phrase said once. `read`: other talk, a take started somewhere in people reading aloud.
    let set: String
    let id: String, voice: String, condition: String
    /// The phrase said; nil for other talk.
    let phrase: String?
    let heard: String?, spoke: Bool, seconds: Double
}

extension AppProbe {
    /// The likeness rule against its two kinds of take, cut the way the phone cuts them (`WakeTakeEnd`): the four wake
    /// phrases in the `say` voices, started half a second before the words, and other talk, a new take every `every`
    /// seconds of all 2.35 hours of reading. Each spelling is then judged by the app's own `WakeEnrollment`.
    func teaching(every: Double = 2.5) async throws {
        var rows: [TeachTake] = []
        for clip in clips where clip.kind == "enroll" || (clip.kind == "positive" && clip.id.contains(".alone.")) {
            guard let start = clip.startMs else { continue }
            rows.append(try await take("say", clip, "", Array(try audio(clip).dropFirst(max(0, start - 500) * 16))))
            try write(rows[rows.count - 1])
        }
        for clip in clips where clip.kind == "speech" {
            let samples = try audio(clip)
            for (number, start) in stride(from: 0, to: samples.count - 48_000, by: Int(every * 16_000)).enumerated() {
                rows.append(try await take("read", clip, "#\(number)", Array(samples[start..<(start + 48_000)])))
                try write(rows[rows.count - 1])
            }
        }
        try summary(rows)
    }

    /// Two shares, by the app's own rule. True takes: said clean and spelled by the model. Other talk: a spelling held
    /// against one of the four phrases. The model gives no spelling for what cannot be a wake phrase, most often because a
    /// take of running talk is too long, so the shares of all takes are lower and stand beside them.
    private func summary(_ rows: [TeachTake]) throws {
        func teaches(_ take: TeachTake, _ phrase: String) -> Bool {
            if case .learned = WakeEnrollment.outcome(phrase: phrase, heard: take.heard, spoke: take.spoke) { return true }
            return take.heard == phrase
        }
        func share(_ part: Int, _ all: Int) -> String { String(format: "%.1f%%", Double(part) * 100 / Double(max(1, all))) }
        let said = rows.filter { $0.set == "say" }, clean = said.filter { $0.condition == "clean" }, spelled = clean.filter { $0.heard != nil }
        let talk = rows.filter { $0.set == "read" }, words = talk.filter { $0.heard != nil }
        let kept = spelled.filter { teaches($0, $0.phrase!) }.count, wrong = phrases.map { phrase in words.filter { teaches($0, phrase) }.count }
        guard spelled.count >= 150, words.count >= 500 else { throw AppProbeError("too few takes") }
        for (phrase, wrong) in zip(phrases, wrong) {
            let own = spelled.filter { $0.phrase == phrase }
            print("teaching \(phrase.replacingOccurrences(of: " ", with: "_")) true_kept=\(own.filter { teaches($0, phrase) }.count)/\(own.count) other_kept=\(wrong)/\(words.count)")
        }
        let noisy = said.filter { $0.condition != "clean" && $0.heard != nil }
        print("teaching noise true_kept=\(noisy.filter { teaches($0, $0.phrase!) }.count)/\(noisy.count) of \(said.count - clean.count) takes")
        let against = wrong.reduce(0, +), pairs = words.count * phrases.count
        print("teaching floor=\(WakeEnrollment.leastLikeness) true_kept=\(share(kept, spelled.count)) (\(kept)/\(spelled.count) spelled, \(share(kept, clean.count)) of \(clean.count) takes) other_kept=\(String(format: "%.2f%%", Double(against) * 100 / Double(pairs))) (\(against)/\(pairs) spelled, \(String(format: "%.2f%%", Double(against) * 100 / Double(talk.count * phrases.count))) of all takes)")
    }

    /// In the pieces the microphone delivers.
    private func take(_ set: String, _ clip: Clip, _ suffix: String, _ samples: [Float]) async throws -> TeachTake {
        var end = WakeTakeEnd(), kept = 0
        for start in stride(from: 0, to: samples.count, by: 1_600) {
            kept = min(samples.count, start + 1_600)
            if end.add(Array(samples[start..<kept])) { break }
        }
        let heard = await detector.spell(Array(samples.prefix(kept)))
        return TeachTake(set: set, id: clip.id + suffix, voice: clip.voice ?? "", condition: clip.condition ?? "clean",
                         phrase: clip.phrase, heard: heard, spoke: end.spoke, seconds: Double(kept) / 16_000)
    }
}
