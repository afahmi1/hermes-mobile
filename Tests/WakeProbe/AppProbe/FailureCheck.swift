import Foundation

/// Models that stop running while the detector listens, as Core ML's can (docs/voice/STANDBY.md, section 7). Each failed
/// look is counted, a dead gate shows too, and a detector made ready again has loaded its models anew.
extension AppProbe {
    func failures(_ clips: [Clip]) async throws {
        func expect(_ ok: Bool, _ what: String) throws { if !ok { throw AppProbeError(what) } }
        func hear(_ samples: [Float]) async -> (wakes: Int, stats: WakeStats) {
            await detector.reset()
            var wakes = 0
            for start in stride(from: 0, to: samples.count, by: 1024) {
                if await detector.feed(Array(samples[start..<min(start + 1024, samples.count)])) != nil { wakes += 1 }
            }
            return (wakes, await detector.stats())
        }
        for clip in clips {
            guard let phrase = clip.phrase else { continue }
            let phrases = WakePhraseSet(phrase: phrase, variants: []), samples = try audio(clip) + [Float](repeating: 0, count: 16_000)
            try await detector.prepare(phrases, tuning: .standard)
            let well = await hear(samples)
            guard well.wakes > 0 else { continue }  // a clip that wakes, so that "nothing" means something
            try expect(well.stats.looks > 0 && well.stats.failures == 0, "healthy: \(well)")

            await detector.probeBreak(.looks)
            let deaf = await hear(samples)
            try expect(deaf.wakes == 0 && deaf.stats.looks == 0 && deaf.stats.failures > 0 && deaf.stats.gateOpenSeconds > 0, "no looks: \(deaf)")
            await detector.reset()
            try expect(await detector.stats().failures == 0, "the count starts over with the others")
            try await detector.prepare(phrases, tuning: .standard)
            let healed = await hear(samples)
            try expect(healed.wakes == well.wakes && healed.stats.failures == 0, "after a new start: \(healed)")

            await detector.probeBreak(.gate)
            let dead = await hear(samples)
            let seconds = samples.count / 4_096 / WakeFailures.framesPerLook
            try expect(dead.wakes == 0 && dead.stats.gateOpenSeconds == 0 && dead.stats.failures == seconds, "no gate: \(dead), not \(seconds)")
            try await detector.prepare(phrases, tuning: .standard)
            let again = await hear(samples)
            try expect(again.wakes == well.wakes && again.stats.failures == 0, "after another: \(again)")
            print("failures looks=\(deaf.stats.failures) of \(well.stats.looks) gate=\(dead.stats.failures) in \(dead.stats.fedSeconds) s, working again after each new start")
            return
        }
        throw AppProbeError("no clip woke it")
    }
}
