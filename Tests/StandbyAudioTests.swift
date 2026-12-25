import Foundation

/// The ring and the listener (docs/voice/STANDBY.md, sections 7 and 8), with samples that carry their own number.
@main @MainActor
struct StandbyAudioTests {
    static func main() async throws {
        await replayThenLive()
        await lateEarlyAndClosed()
        await streamsAgainstALiveWriter()
        await aReaderThatStopsReading()
        beats()
        try await listenerNumbersAreTheRings()
        try await fallingBehindStartsAgain()
        print("StandbyAudio: ok (replay to live, a live writer, heartbeats, the detector's positions)")
    }

    static func numbers(_ range: Range<Int64>) -> [Float] { range.map(Float.init) }

    /// Reads until the stream ends or `count` samples came.
    static func collect(_ stream: AsyncStream<[Float]>, _ count: Int = .max) async -> [Float] {
        var out: [Float] = []
        for await piece in stream { out += piece; if out.count >= count { break } }
        return out
    }

    static func replayThenLive() async {
        let ring = StandbyRing()
        for start in stride(from: Int64(0), to: 48_000, by: 1_600) { _ = ring.append(numbers(start..<start + 1_600)) }
        // The conversation's case: 200 ms before the phrase end, then what he says next.
        let live = ring.stream(from: 44_800), other = ring.stream(from: 47_999)
        for start in stride(from: Int64(48_000), to: 80_000, by: 1_000) { _ = ring.append(numbers(start..<start + 1_000)) }
        ring.close()
        let heard = await collect(live), second = await collect(other)
        precondition(heard == numbers(44_800..<80_000), "no gap and no repeat where the ring meets the live audio")
        precondition(second == numbers(47_999..<80_000), "two at once do not disturb each other")
    }

    static func lateEarlyAndClosed() async {
        let ring = StandbyRing()
        _ = ring.append(numbers(0..<200_000))  // one piece longer than the ring
        let old = ring.stream(from: 5), minus = ring.stream(from: -3_200), future = ring.stream(from: 200_700)
        precondition(ring.head == 200_000 && ring.read(from: 0).start == 72_000 && ring.read(from: 0, limit: 10).samples == numbers(72_000..<72_010))
        for start in stride(from: Int64(200_000), to: 202_000, by: 500) { _ = ring.append(numbers(start..<start + 500)) }
        ring.close()
        let all = [await collect(old), await collect(minus), await collect(future)]
        precondition(all[0] == numbers(72_000..<202_000) && all[1] == all[0], "older than 8 s starts at the oldest still held")
        precondition(all[2] == numbers(200_700..<202_000), "a number not reached yet waits for it")
        let after = await collect(ring.stream(from: 0))
        precondition(after.isEmpty && ring.read(from: 0).samples.allSatisfy { $0 == 0 } && !ring.append([1]), "nothing is left after closing")
        for await _ in ring.arrivals() { preconditionFailure("a closed ring has no arrivals") }
    }

    static func streamsAgainstALiveWriter() async {
        let ring = StandbyRing(), total: Int64 = 480_000
        let writer = Task.detached {
            var random = SystemRandomNumberGenerator(), next: Int64 = 0
            while next < total {
                let end = min(total, next + Int64.random(in: 1...2_000, using: &random))
                _ = ring.append((next..<end).map(Float.init))
                next = end
                if Int.random(in: 0..<40, using: &random) == 0 { await Task.yield() }
            }
            ring.close()
        }
        var checked = 0
        await withTaskGroup(of: (Int64, [Float]).self) { group in
            while ring.head < total {
                let from = ring.head - Int64.random(in: 0...20_000)
                let stream = ring.stream(from: from)
                group.addTask { (from, await collect(stream, 25_000)) }
                await Task.yield()
            }
            for await (from, heard) in group where !heard.isEmpty {
                let first = Int64(heard[0])
                precondition(heard == numbers(first..<first + Int64(heard.count)), "a hole or a repeat after \(first)")
                precondition(from < 0 || first == from, "it starts where it was asked to: \(from), got \(first)")
                checked += 1
            }
        }
        await writer.value
        precondition(checked > 10, "only \(checked) streams were opened while it wrote")
    }

    /// Memory stays bounded for hours: a reader a minute behind is ended, never handed a hole.
    static func aReaderThatStopsReading() async {
        let ring = StandbyRing()
        let stuck = ring.stream(from: 0), other = ring.stream(from: 0)
        let reading = Task { await collect(other) }
        for start in stride(from: Int64(0), to: 1_600 * 700, by: 1_600) {
            _ = ring.append(numbers(start..<start + 1_600))
            if start % 16_000 == 0 { try? await Task.sleep(for: .milliseconds(1)) }
        }
        let late = await collect(stuck)
        precondition(late == numbers(0..<960_000), "60 s of tap buffers, then the end: \(late.count)")
        ring.close()
        let all = await reading.value
        precondition(all == numbers(0..<1_120_000), "the one that reads loses nothing: \(all.count)")
    }

    static func beats() {
        let ring = StandbyRing(beatEvery: 2)
        var due: [Int64] = []
        for index in 0..<100 { if ring.append([Float](repeating: 0.1, count: 1_600)) { due.append(Int64(index + 1) * 1_600) } }
        precondition(due == [32_000, 64_000, 96_000, 128_000, 160_000], "every 2 s of audio, no timer: \(due)")
        ring.beat(every: 1)
        precondition(!ring.append([Float](repeating: 0.1, count: 15_999)) && ring.append([0.1]))
    }

    static func listenerNumbersAreTheRings() async throws {
        let ring = StandbyRing(), detector = Notebook(wakeAfter: 20_000)
        var wakes: [WakeEvent] = []
        let listener = StandbyListener(detector, ring: ring) { wakes.append($0) }
        try await listener.prepare(WakePhraseSet(phrase: "Hey Prometheus", variants: []), tuning: .standard)
        _ = ring.append(numbers(0..<10_000))  // before it listens
        listener.start()
        try await feed(ring, 10_000..<50_000, until: { wakes.count == 1 })
        precondition(wakes[0].phraseEnd == 30_000, "20,000 samples after it began at 10,000: \(wakes)")
        let fed = await detector.pages
        precondition(fed.count == 1 && fed[0].first == 10_000 && fed[0] == numbers(10_000..<10_000 + Int64(fed[0].count)))
        let end = ring.head
        _ = ring.append(numbers(end..<end + 9_000))  // the conversation: nothing is fed
        try await Task.sleep(for: .milliseconds(30))
        let quiet = await detector.pages
        precondition(quiet == fed && wakes.count == 1)
        listener.start()
        let again = ring.head
        try await feed(ring, again..<again + 40_000, until: { wakes.count == 2 })
        precondition(wakes[1].phraseEnd == again + 20_000)
        let stats = await listener.stats(), last = await detector.pages.last!.count
        precondition(stats.wakes == 2 && abs(stats.fedSeconds - Double(fed[0].count + last) / 16_000) < 0.001, "counts go on across resets: \(stats)")
        // Changed in the middle of listening: it goes on, from now.
        listener.start()
        try await listener.prepare(WakePhraseSet(phrase: "Okay Firebringer", variants: []), tuning: .standard)
        let now = ring.head
        try await feed(ring, now..<now + 40_000, until: { wakes.count == 3 })
        listener.stop()
        let phrases = await detector.phrases
        precondition(wakes[2].phraseEnd >= now + 20_000 && phrases == ["Hey Prometheus", "Okay Firebringer"])
    }

    static func fallingBehindStartsAgain() async throws {
        let ring = StandbyRing(), detector = Notebook(wakeAfter: 160_000)
        var wakes: [WakeEvent] = []
        let listener = StandbyListener(detector, ring: ring) { wakes.append($0) }
        listener.start()
        try await Task.sleep(for: .milliseconds(20))
        await detector.hold(true)
        _ = ring.append(numbers(0..<1_600))
        try await Task.sleep(for: .milliseconds(20))
        _ = ring.append(numbers(1_600..<301_600))  // 18 s while one look hangs
        await detector.hold(false)
        for _ in 0..<2_000 where await detector.pages.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
        let again = await detector.pages.count
        precondition(again == 2, "it did not begin again after the hole")
        try await feed(ring, 301_600..<500_000, until: { wakes.count == 1 })
        let pages = await detector.pages
        precondition(pages.count == 2 && pages[1].first == 173_600, "the hole is not fed across: it begins again at the oldest held")
        precondition(wakes[0].phraseEnd == 173_600 + 160_000, "\(wakes)")
    }

    /// Appends the range in tap-sized pieces at a pace the listener can follow.
    static func feed(_ ring: StandbyRing, _ range: Range<Int64>, until done: () -> Bool) async throws {
        var next = range.lowerBound
        while !done() {
            precondition(next < range.upperBound, "it never came")
            let end = min(range.upperBound, next + 1_600)
            _ = ring.append(numbers(next..<end))
            next = end
            try await Task.sleep(for: .milliseconds(3))
        }
    }

    /// Writes down what it is fed, one page per reset, and wakes once a page is `wakeAfter` samples long.
    actor Notebook: WakeDetecting {
        private let wakeAfter: Int
        private(set) var pages: [[Float]] = []
        private(set) var phrases: [String] = []
        private var page: [Float] = [], wakes = 0, held = false
        init(wakeAfter: Int) { self.wakeAfter = wakeAfter }

        func hold(_ on: Bool) { held = on }
        func prepare(_ set: WakePhraseSet, tuning: WakeTuning) async throws { phrases.append(set.phrase); await reset() }
        func reset() async { page = []; wakes = 0 }
        func stats() async -> WakeStats { WakeStats(fedSeconds: Double(page.count) / 16_000, wakes: wakes) }
        func feed(_ samples: [Float]) async -> WakeEvent? {
            while held { try? await Task.sleep(for: .milliseconds(2)) }
            if page.isEmpty { pages.append([]) }
            let before = page.count
            page += samples
            pages[pages.count - 1] = page
            guard before < wakeAfter, page.count >= wakeAfter else { return nil }
            wakes += 1
            return WakeEvent(score: -0.1, phraseEnd: Int64(wakeAfter), variant: 0, look: 1, lookMs: 5)
        }
    }
}
