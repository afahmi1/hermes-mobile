import Foundation

/// The W1 spike's stored model output: which windows it looked at, and what each phrase scored there.
struct StoredLooks {
    struct Look: Decodable { let ms: Int, fromMs: Int }
    struct Log: Decodable { let id: String, ms: Int, openMs: [Int], looks: [Look] }
    private struct Line: Decodable {
        struct Event: Decodable { let score: Float, ms: Int }
        let id, phrase: String, events: [Event]
    }

    private var logs: [String: (log: Log, file: String)] = [:]
    private var scores: [String: [String: [Int: Float]]] = [:]

    init(_ results: URL) throws {
        let folder = results.appendingPathComponent("ctc-base")
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.pathExtension == "jsonl" {
            for log in try AppProbe.read(Log.self, file) { logs[log.id] = (log, file.lastPathComponent) }
        }
        for line in try AppProbe.read(Line.self, results.appendingPathComponent("scores/ctc-none.jsonl")) {
            scores[line.id, default: [:]][line.phrase] = Dictionary(line.events.map { ($0.ms, $0.score) }, uniquingKeysWith: max)
        }
    }

    func has(_ clip: Clip, _ armed: [String]) -> Bool { logs[clip.id] != nil && armed.allSatisfy { scores[clip.id]?[$0] != nil } }
    func file(_ clip: Clip) -> String { logs[clip.id]?.file ?? "" }

    /// The spike looked every half second for as long as the gate was open, at the next 100 ms tap. Of those, the ones the
    /// app's own schedule asks for. The app takes each at its next voice frame instead, so the audio ends elsewhere.
    func looks(_ clip: Clip) -> [Look] {
        guard let log = logs[clip.id]?.log else { return [] }
        var out: [Look] = []
        for (index, open) in log.openMs.enumerated() {
            let until = index + 1 < log.openMs.count ? log.openMs[index + 1] : Int.max
            let utterance = log.looks.filter { $0.ms >= open && $0.ms < until }
            guard let first = utterance.first, let last = utterance.last else { continue }
            var schedule = WakeLooks(tuning: .standard)
            schedule.begin(at: Int64(first.fromMs * 16))
            for look in utterance {
                // The last look came from the gate closing, unless the clip ended first.
                let closing = look.ms == last.ms && look.ms < log.ms
                if schedule.due(through: Int64(look.ms * 16), closing: closing) != nil { out.append(look) }
            }
        }
        return out
    }

    func best(_ clip: Clip, _ armed: [String], _ looks: [Look]) -> Float? {
        armed.flatMap { phrase in looks.compactMap { scores[clip.id]?[phrase]?[$0.ms] } }.max()
    }
}

extension AppProbe {
    private static func wakes(_ score: Float?) -> Bool { score.map { $0 >= WakeTuning.standard.threshold } ?? false }

    /// Check a. The live decision against the spike's stored one, and, to tell the reasons apart, the spike's own windows
    /// scored again in this process.
    func compare() async throws {
        let stored = try StoredLooks(root.appendingPathComponent("results"))
        let near = clips.filter { $0.kind == "near" && stored.has($0, phrases) }
        // A reader's opening words stand in for a phrase only where the app would accept them as one.
        func sample(_ kind: String, _ file: String, each: Int) -> [Clip] {
            let found = clips.filter {
                $0.kind == kind && stored.has($0, [$0.phrase ?? ""]) && stored.file($0).hasPrefix(file) && WakePhraseCheck.problem($0.phrase ?? "") == nil
            }
            let groups = Dictionary(grouping: found, by: { $0.condition ?? "" })
            return groups.keys.sorted().flatMap { Self.spread(groups[$0]!, count: each) }
        }
        let groups = [("voices", sample("positive", "all-", each: 16)), ("near", Self.spread(near, count: 160)),
                      ("people", sample("real", "realcond-", each: 36))]
        var shown = 0, total = 0, agreed = 0
        for (name, clips) in groups {
            var agree = 0, again = 0, same = 0, scored = 0, wakes = (stored: 0, live: 0), kinds = ["look-time": 0, "core-ml-state": 0]
            for clip in clips {
                let armed = name == "near" ? phrases : [clip.phrase!], pcm = try audio(clip), looks = stored.looks(clip)
                var trial = try await replay(clip.id, pcm, armed: armed)
                trial.group = name
                trial.stored = stored.best(clip, armed, looks)
                for look in looks {
                    let score = try await detector.probeScoreWindow(Array(pcm[(look.fromMs * 16)..<min(look.ms * 16, pcm.count)]))
                    trial.again = [trial.again, score].compactMap { $0 }.max()
                }
                try write(trial)
                let then = Self.wakes(trial.stored), now = Self.wakes(trial.again), live = trial.wakes > 0
                wakes.stored += then ? 1 : 0; wakes.live += live ? 1 : 0
                agree += live == then ? 1 : 0; again += now == then ? 1 : 0
                // The spike kept no score under -2.
                if let old = trial.stored, let new = trial.again { scored += 1; same += abs(old - new) < 0.002 ? 1 : 0 }
                guard live != then else { continue }
                let kind = now == then ? "look-time" : "core-ml-state"
                kinds[kind]! += 1
                shown += 1
                print("disagree \(shown) \(clip.id) stored=\(Self.score(trial.stored)) live=\(Self.score(trial.bestScore)) same_windows_now=\(Self.score(trial.again)) kind=\(kind)")
            }
            total += clips.count; agreed += agree
            print("compare \(name) n=\(clips.count) stored_wakes=\(wakes.stored) live_wakes=\(wakes.live) live_agrees=\(agree) same_windows_agree=\(again) same_windows_equal_score=\(same)/\(scored) disagree_look_time=\(kinds["look-time"]!) disagree_core_ml_state=\(kinds["core-ml-state"]!)")
        }
        print("compare n=\(total) live_agrees=\(agreed)")
        guard total >= 300 else { throw AppProbeError("fewer than 300 clips with stored scores") }
    }

    /// Every clip that has a phrase in it, live, beside the spike's stored count for the same looks: the `say` voices, or
    /// people reading in noise, whose stored scores were made in the Core ML state a healthy process has.
    func hits(_ check: String) async throws {
        let stored = try StoredLooks(root.appendingPathComponent("results")), readers = check == "readers"
        let all = clips.filter {
            $0.kind == (readers ? "real" : "positive") && stored.has($0, [$0.phrase ?? ""]) && WakePhraseCheck.problem($0.phrase ?? "") == nil
                && (!readers || stored.file($0).hasPrefix("realcond-"))
        }
        var counts: [String: (n: Int, stored: Int, live: Int)] = [:]
        for clip in all {
            var trial = try await replay(clip.id, audio(clip), armed: [clip.phrase!])
            trial.stored = stored.best(clip, [clip.phrase!], stored.looks(clip))
            try write(trial)
            for key in [clip.condition!, readers ? nil : clip.phrase!, "all"].compactMap({ $0 }) {
                let old = counts[key] ?? (0, 0, 0)
                counts[key] = (old.n + 1, old.stored + (Self.wakes(trial.stored) ? 1 : 0), old.live + (trial.wakes > 0 ? 1 : 0))
            }
        }
        for (key, count) in counts.sorted(by: { $0.key < $1.key }) where key != "all" {
            print("\(check)_by \(key.replacingOccurrences(of: " ", with: "_")) n=\(count.n) stored=\(count.stored) live=\(count.live)")
        }
        print("\(check) n=\(all.count) stored=\(counts["all"]!.stored) live=\(counts["all"]!.live)")
    }
}
