import Foundation

@main
struct WakePhraseTests {
    static func main() async throws {
        textAndEnrollment()
        otherTalkTeachesNothing()
        trueTakesTeach()
        aTakeHasOneOutcome()
        aTakeEndsByItself()
        scoring()
        gateAndSchedule()
        failuresAreCounted()
        tuning()
        try await streamAndScript()
        print("WakePhrase: normalization, phrase rules, CTC, cooldown, timing, tuning and scripted seam passed")
    }

    static func expect(_ condition: @autoclosure () -> Bool, _ what: String = "", line: UInt = #line) {
        precondition(condition(), "WakePhraseTests.swift:\(line) \(what)")
    }

    /// The detector reports what its models could not do (`WakeStats.failures`), a dead gate included.
    static func failuresAreCounted() {
        var failures = WakeFailures()
        failures.gate(ok: true); failures.look(ok: true)
        expect(failures.count == 0 && !failures.broken)
        failures.look(ok: false)
        failures.gate(ok: true)
        expect(failures.count == 1 && failures.broken, "a gate that works does not make up for the look")
        failures.look(ok: true)
        expect(failures.count == 1 && !failures.broken)
        // One lost frame is a quarter of a second nobody misses.
        for _ in 0..<50 { for ok in [false, false, false, true] { failures.gate(ok: ok) } }
        expect(failures.count == 1 && !failures.broken)
        // The gate is dead: no look will ever begin, and each second says so.
        for _ in 0..<12 { failures.gate(ok: false) }
        expect(failures.count == 4 && failures.broken, "\(failures)")
        failures.reset()
        expect(failures.count == 0 && failures.broken, "counted from nothing, on the same models")
        failures.gate(ok: true)
        expect(!failures.broken)
        expect(WakeStats(fedSeconds: 1, gateOpenSeconds: 1, looks: 1, lookMsP50: 1, lookMsP90: 1, wakes: 1).failures == 0)
    }

    static func textAndEnrollment() {
        for (input, expected) in [("  Hey, Prométheus!  ", "hey prometheus"),
                                  ("What’s on, ＯＫ-day?", "whats on ok day"), ("Olé Zoë", "ole zoe"), ("...", "")] {
            expect(WakeText.normalize(input) == expected)
        }
        expect(WakePhraseCheck.problem(" ?! ") == .empty)
        expect(WakePhraseCheck.problem("hey max") == .tooShort(letters: 6))
        expect(WakePhraseCheck.problem("hey r2d2 unit") == .hasNumbers)
        expect(WakePhraseCheck.problem("there was nothing") == .tooCommon)
        expect(WakePhraseCheck.problem("would you kindly answer the telephone") == .tooLong)
        expect(WakePhraseCheck.problem("Hey Prometheus") == nil)
        expect(WakePhraseCheck.problem("abcdefgh") == nil)
        expect(WakePhraseCheck.problem(String(repeating: "x", count: 24)) == nil)
        let english = Dictionary(uniqueKeysWithValues: "abcdefghijklmnopqrstuvwxyz".enumerated().map { ($0.offset + 1, String($0.element)) })
        expect(WakePhraseCheck.problem("hey zorvax", vocabulary: english, blank: 0) == nil)
        expect(WakePhraseCheck.problem("hey zorvax", vocabulary: [1: "hey"], blank: 0) == .unspellable)
        let heard = ["hazelvax", "Hazel vex", "hey zorvax", "ax", "he is off", "", "hazelvax", "hey zoe 9", "bad漢字again"]
        expect(WakeEnrollment.variants(phrase: "hey zorvax", heard: heard, vocabulary: english, blank: 0) == ["hazelvax", "hazel vex"])
        expect(WakeEnrollment.variants(phrase: "okay firebringer", heard: ["hazelvax"], vocabulary: english, blank: 0).isEmpty)
        expect(WakeEnrollment.variants(phrase: "hey zorvax", heard: [String(repeating: "x", count: 19)], vocabulary: english, blank: 0).isEmpty)
    }

    /// The lab found these two (REPORT-p2.md): long enough and spellable, so each became a spelling of "Hey Hermes".
    static func otherTalkTeachesNothing() {
        for talk in ["the weather is fine", "turn it up louder"] {
            expect(WakeEnrollment.variants(phrase: "Hey Hermes", heard: [talk]).isEmpty, talk)
            for phrase in ["Hey Hermes", "Hey Prometheus", "Hey Zorvax", "Okay Firebringer"] {
                expect(WakeEnrollment.outcome(phrase: phrase, heard: talk) == .refused(.unlike), "\(talk) for \(phrase)")
            }
        }
        // What the wake model wrote for people reading aloud.
        for (phrase, talk) in [("Hey Hermes", "to their banks"), ("Hey Prometheus", "they be found here they"), ("Hey Zorvax", "by yourselves"),
                               ("Okay Firebringer", "look a little closer"), ("Hey Prometheus", "went like the wind")] {
            expect(WakeEnrollment.outcome(phrase: phrase, heard: talk) == .refused(.unlike), "\(talk) for \(phrase)")
        }
    }

    /// What the wake model really wrote for the four phrases in the `say` voices.
    static func trueTakesTeach() {
        for (phrase, heard) in [("Hey Prometheus", ["hy prometheus", "a promesus", "pyrometheus", "kay from eus", "cameame promesus", "hyometeias"]),
                                ("Hey Hermes", ["they hermes", "pay armies", "pay youres", "theyar mees", "okayay hermes"]),
                                ("Hey Zorvax", ["gesorvax", "haz or vaxs", "these are facts", "pase or backs", "is all acts"]),
                                ("Okay Firebringer", ["ok fibbreiner", "okayk fibrina", "okay faber", "okay i open up"])] {
            for spelling in heard { expect(WakeEnrollment.outcome(phrase: phrase, heard: spelling) == .learned(spelling), "\(spelling) for \(phrase)") }
            expect(WakeEnrollment.variants(phrase: phrase, heard: heard) == heard)
        }
    }

    static func aTakeHasOneOutcome() {
        func outcome(_ heard: String?, spoke: Bool = true, known: [String] = ["hey promethius"]) -> WakeEnrollment.Outcome {
            WakeEnrollment.outcome(phrase: "Hey, Prometheus!", known: known, heard: heard, spoke: spoke)
        }
        expect(outcome("Hey Promethius", known: []) == .learned("hey promethius"))
        expect(outcome("hey promethius") == .known("hey promethius") && outcome("HEY PROMETHEUS") == .known("hey prometheus"))
        expect(outcome(nil, spoke: false) == .refused(.nothingHeard) && outcome("", spoke: false) == .refused(.nothingHeard))
        expect(outcome(nil) == .refused(.unusable(nil)), "`spell` found words that cannot be a phrase, and does not say which rule")
        expect(outcome("hey prom") == .refused(.unusable(.tooShort(letters: 7))) && outcome("what do you want there") == .refused(.unusable(.tooCommon)))
        expect(outcome("hey prometheus what is on my calendar") == .refused(.unusable(.tooLong)))
        expect(outcome("the weather is fine") == .refused(.unlike))
        expect(WakeEnrollment.outcome(phrase: "Hey Hermes", heard: "hey hermies", problem: { _ in .unspellable }) == .refused(.unusable(.unspellable)))
        // Letters only, whatever the case, the marks and the spaces; 1 for the same, 0 for nothing in common.
        expect(WakeEnrollment.likeness("Hey, Zorvax!", "heyzor vax") == 1 && WakeEnrollment.likeness("fff", "aaa") == 0 && WakeEnrollment.likeness("", "a") == 0)
        expect(WakeEnrollment.likeness("hey fotoks", "hey photox") == 1 && WakeEnrollment.likeness("hey bob", "hey pop") > WakeEnrollment.likeness("hey bob", "hey sos"))
        expect(WakeEnrollment.likeness("hey hermes", "pay armies") == WakeEnrollment.likeness("pay armies", "hey hermes"))
    }

    /// Loudness only: his speech and then 0.6 s of quiet, or 3 s. The size of the pieces changes nothing.
    static func aTakeEndsByItself() {
        /// Seconds of noise at a level in dB.
        func sound(_ parts: [(seconds: Double, level: Double)]) -> [Float] {
            var random: UInt32 = 7
            return parts.flatMap { part in
                (0..<Int(part.seconds * 16_000)).map { _ -> Float in
                    random = random &* 1_664_525 &+ 1_013_904_223
                    return Float(pow(10, part.level / 20)) * (Float(random >> 8) / Float(1 << 23) - 1) * 1.73
                }
            }
        }
        func end(_ parts: [(Double, Double)], piece: Int = 1_600) -> (seconds: Double?, spoke: Bool) {
            let samples = sound(parts.map { (seconds: $0.0, level: $0.1) })
            var take = WakeTakeEnd()
            for start in stride(from: 0, to: samples.count, by: piece) {
                if take.add(Array(samples[start..<min(start + piece, samples.count)])) { return (Double(min(start + piece, samples.count)) / 16_000, take.spoke) }
            }
            return (nil, take.spoke)
        }
        let said = end([(0.5, -60), (1.1, -25), (3, -60)])
        expect(said.spoke && abs(said.seconds! - 2.2) < 0.11, "\(said)")
        for piece in [160, 320, 1_024, 4_800] {
            let same = end([(0.5, -60), (1.1, -25), (3, -60)], piece: piece)
            expect(same.spoke && abs(same.seconds! - 2.2) < 0.02 + Double(piece) / 16_000, "\(piece): \(same)")
        }
        // A gap between the words is not the end, a knock is not speech, and talk that goes on is cut at 3 s.
        expect(abs(end([(0.3, -60), (0.4, -25), (0.4, -60), (0.5, -25), (3, -60)]).seconds! - 2.2) < 0.11)
        let knock = end([(0.3, -60), (0.1, -15), (4, -60)]), talk = end([(6, -25)]), room = end([(0.2, -60), (6, -25)])
        expect(!knock.spoke && abs(knock.seconds! - 3) < 0.11 && !talk.spoke && room.spoke && abs(room.seconds! - 3) < 0.11)
        // Exact silence has no level. It must not turn the first faint sound into speech.
        let silence = end([(4, -200)]), faint = end([(1, -200), (4, -65)])
        expect(!silence.spoke && !faint.spoke && abs(faint.seconds! - 3) < 0.11)
        expect(end([(0.5, -60), (1, -25), (0.4, -60)]).seconds == nil, "still open")
    }

    static func scoring() {
        let vocab = [1: "▁he", 2: "y", 3: "▁He", 4: "▁", 5: "b", 6: "o", 7: "bo", 8: "h", 9: "e", 10: ",", 11: "▁no"]
        func rows(_ symbols: [Int]) -> [[Float]] { symbols.map { symbol in (0...11).map { $0 == symbol ? log(0.99) : log(0.01 / 11) } } }
        let phrase = CtcPhrase(phrase: "Hey, bo", vocabulary: vocab, blank: 0)!
        for said in [[0, 1, 2, 0, 4, 7, 0], [0, 3, 2, 10, 4, 5, 6, 0], [4, 8, 9, 0, 2, 0, 4, 7], [3, 2, 7]] {
            expect(phrase.best(rows(said))?.score == 0)
        }
        let hey = CtcPhrase(phrase: "hey", vocabulary: vocab, blank: 0)!
        expect(hey.best(rows([11, 0, 0, 1, 1, 0, 2, 0, 11])) == .init(score: 0, start: 3, end: 7))
        let exact = phrase.best(rows([1, 2, 4, 7]))!.score
        let half = phrase.best(rows([1, 2, 0, 0]))!.score
        let other = phrase.best(rows([11, 11, 0, 0]))!.score
        expect(exact > half && half > other)
        let repeated = CtcPhrase(phrase: "bb", vocabulary: vocab, blank: 0)!
        expect(repeated.best(rows([4, 5, 0, 5]))?.score == 0)
        expect(repeated.best(rows([4, 5, 5, 5]))!.score < -1)
        expect(CtcPhrase(phrase: "hey zoe", vocabulary: vocab, blank: 0) == nil)
        expect(CtcPhrase(phrase: "unk", vocabulary: [1: "<unk>"], blank: 0) == nil)
        expect(CtcPhrase.text([[0, 1]], vocabulary: [1: "<unk>"], blank: 0).isEmpty)
        expect(CtcPhrase(phrase: "...", vocabulary: vocab, blank: 0) == nil)
        expect(phrase.best(rows([1, 2])) == nil && phrase.best([]) == nil && phrase.best([[0]]) == nil)
        expect(CtcPhrase.text(rows([0, 3, 3, 0, 2, 4, 5, 5, 0, 5, 6]), vocabulary: vocab, blank: 0) == "Hey bbo")
        expect(CtcPhrase.text([], vocabulary: vocab, blank: 0).isEmpty)
        let typed = WakePhrase(typed: "hey bo", vocabulary: vocab, blank: 0)!
        let enrolled = WakePhrase(typed: "hey bo", variants: ["zzz", "no bo"], vocabulary: vocab, blank: 0)!
        let said = rows([11, 0, 5, 6])
        expect(typed.best(said)!.hit.score < -1)
        expect(enrolled.best(said)?.hit.score == 0 && enrolled.best(said)?.variant == 2)
        expect(enrolled.best(rows([1, 2, 4, 7]))?.variant == 0)
        expect(WakePhrase(typed: "zoe", vocabulary: vocab, blank: 0) == nil)
    }

    static func gateAndSchedule() {
        var gate = WakeGate(tuning: .standard)
        let probabilities: [Float] = [0.1, 0.4, 0.5, 0.35, 0.1, 0.1, 0.8, 0.1, 0.1, 0.1, 0.1]
        expect(probabilities.indices.map { gate.step(probabilities[$0], from: Int64($0 * 4096)) } ==
               [.idle, .idle, .open, .feed, .feed, .feed, .feed, .feed, .feed, .close, .idle])
        expect(!gate.isOpen)
        expect(gate.step(0.9, from: 50_000) == .open)
        gate.detected(at: 55_000)
        expect(!gate.isOpen && gate.step(0.9, from: 86_999) == .idle && gate.step(0.9, from: 87_000) == .open)
        gate.reset()
        expect(!gate.isOpen)

        /// Where the looks end when the detector comes by every `step` samples, counted from the start of the speech.
        func ends(_ tail: Double, step: Int) -> [Int64] {
            var tuning = WakeTuning.standard
            tuning.tailEvery = tail
            var looks = WakeLooks(tuning: tuning)
            looks.begin(at: 10_000)
            let ranges = stride(from: 10_000, through: 160_000, by: step).compactMap { looks.due(through: Int64($0)) }
            expect(ranges.allSatisfy { $0.count <= 48_000 })
            expect(ranges.first?.lowerBound == 10_000)
            return ranges.map { $0.upperBound - 10_000 }
        }
        expect(ends(2, step: 160) == [16_000, 24_000, 32_000, 40_000, 48_000, 80_000, 112_000, 144_000])
        expect(ends(0, step: 160) == [16_000, 24_000, 32_000, 40_000, 48_000])
        // On the voice frames each look comes at the first one after its time and hears all of it.
        expect(ends(2, step: 4_096) == [16_384, 24_576, 32_768, 40_960, 49_152, 81_920, 114_688, 147_456])
        var often = WakeTuning.standard
        often.lookEvery = 0.25
        var twice = WakeLooks(tuning: often)
        twice.begin(at: 0)
        expect(twice.due(through: 20_480) == 0..<20_480, "1.0 and 1.25 s fall in one frame")
        expect(twice.due(through: 20_480) == nil)
        var looks = WakeLooks(tuning: .standard)
        expect(looks.due(through: 20_000) == nil)
        looks.begin(at: 0)
        expect(looks.due(through: 12_288, closing: true) == 0..<12_288)
        expect(looks.due(through: 12_288, closing: true) == nil)
        looks.end()
        expect(looks.due(through: 20_000) == nil)
        // He talks, says the phrase and waits for the chime: the gate closes between two tail looks, and the last words
        // still get one. Not when the tail is off, and not right after a look that already heard them.
        let closings: [(Double, Range<Int64>?)] = [(2, 17_536..<65_536), (0, nil)]
        for (tail, closes) in closings {
            var tuning = WakeTuning.standard
            tuning.tailEvery = tail
            var looks = WakeLooks(tuning: tuning)
            looks.begin(at: 0)
            expect(looks.due(through: 49_152) == 1_152..<49_152)
            expect(looks.due(through: 65_536) == nil)
            expect(looks.due(through: 65_536, closing: true) == closes)
            expect(looks.due(through: 65_536, closing: true) == nil)
        }
        looks.begin(at: 0)
        expect(looks.due(through: 77_824) != nil)
        expect(looks.due(through: 81_920) == 33_920..<81_920)
        expect(looks.due(through: 86_016, closing: true) == nil)
        let range: Range<Int64> = 10_300..<20_000
        for (score, wakes) in [(Float(-0.4), true), (-0.399, true), (-0.401, false), (-999, false), (.infinity, false), (.nan, false)] {
            let event = WakeLooks.event(hit: .init(score: score, start: 1, end: 6), variant: 2,
                                        range: range, threshold: -0.4, look: 3, lookMs: 42)
            expect((event != nil) == wakes)
            if let event { expect(event.phraseEnd == 17_980 && event.variant == 2 && event.look == 3 && event.lookMs == 42) }
        }
        expect(WakeLooks.event(hit: .init(score: 0, start: 0, end: 8), variant: 0,
                               range: range, threshold: -0.4, look: 1, lookMs: 0)?.phraseEnd == 20_000)
    }

    static func tuning() {
        let standard = WakeTuning.standard
        expect(standard == standard.clamped() && standard.threshold == -0.4 && standard.leadMs == 200)
        let low = WakeTuning(threshold: -99, firstLook: -1, lookEvery: 0, stopAfter: 0, tailEvery: 0.4, cooldown: 0,
                             leadMs: -1, gateOpen: 0, gateClose: 0, quietFrames: 0, prerollFrames: -1, windowSeconds: 0).clamped()
        expect(low == WakeTuning(threshold: -2, firstLook: 0.5, lookEvery: 0.25, stopAfter: 1, tailEvery: 1, cooldown: 0.5,
                                 leadMs: 0, gateOpen: 0.1, gateClose: 0.05, quietFrames: 1, prerollFrames: 0, windowSeconds: 0.5))
        let high = WakeTuning(threshold: 99, firstLook: 99, lookEvery: 99, stopAfter: 99, tailEvery: 99, cooldown: 99,
                              leadMs: 999, gateOpen: 9, gateClose: 9, quietFrames: 999, prerollFrames: 999, windowSeconds: 999).clamped()
        expect(high == WakeTuning(threshold: 0, firstLook: 2, lookEvery: 2, stopAfter: 10, tailEvery: 10, cooldown: 10,
                                  leadMs: 500, gateOpen: 0.95, gateClose: 0.9, quietFrames: 16, prerollFrames: 8, windowSeconds: 3))
        var bad = standard
        bad.firstLook = .nan
        bad.threshold = .infinity
        bad.tailEvery = 0
        var off = standard
        off.tailEvery = 0
        expect(bad.clamped() == off)
        let data = try! JSONEncoder().encode(standard)
        expect((try! JSONDecoder().decode(WakeTuning.self, from: data)) == standard)
    }

    static func streamAndScript() async throws {
        let samples = (0..<12_401).map(Float.init)
        for chunk in [160, 1024, 4800, samples.count] {
            var frames = WakeFramer(frameSize: 4096)
            var seen: [Int64] = []
            for start in stride(from: 0, to: samples.count, by: chunk) {
                let piece = Array(samples[start..<min(start + chunk, samples.count)])
                var offset = 0
                while let frame = frames.take(from: piece, offset: &offset) {
                    expect(frame.samples.first == Float(frame.start) && frame.samples.last == Float(frame.start + 4095))
                    seen.append(WakeLooks.event(hit: .init(score: 0, start: 0, end: 2), variant: 0,
                                                range: frame.start..<(frame.start + 4096), threshold: -0.4,
                                                look: 1, lookMs: 0)!.phraseEnd)
                }
            }
            expect(seen == [2560, 6656, 10752] && frames.fed == 12_401)
            frames.reset()
            expect(frames.fed == 0)

            let event = WakeEvent(score: 0, phraseEnd: 5432, variant: 0, look: 1, lookMs: 0)
            let detector = ScriptedWakeDetector(events: [event])
            try await detector.prepare(.init(phrase: "hey prometheus", variants: []), tuning: .standard)
            var wakes: [WakeEvent] = []
            for start in stride(from: 0, to: samples.count, by: chunk) {
                if let wake = await detector.feed(Array(samples[start..<min(start + chunk, samples.count)])) { wakes.append(wake) }
            }
            let stats = await detector.stats()
            expect(wakes == [event] && stats.wakes == 1 && stats.fedSeconds == Double(samples.count) / 16_000)
            await detector.reset()
            let reset = await detector.stats()
            expect(reset == WakeStats())
            let repeated = await detector.feed(samples)
            expect(repeated == event)
        }
    }
}
