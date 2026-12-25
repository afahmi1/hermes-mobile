import Foundation

/// The caller runs streaming VAD on 256 ms frames and supplies their absolute sample indices.
struct WakeGate: Sendable {
    enum Step: Equatable { case idle, open, feed, close }

    static let sampleRate = 16_000
    let tuning: WakeTuning
    private(set) var isOpen = false
    private var quiet = 0
    private var coolUntil: Int64 = 0

    init(tuning: WakeTuning) { self.tuning = tuning.clamped() }

    mutating func step(_ probability: Float, from start: Int64) -> Step {
        guard start >= coolUntil else { return .idle }
        if !isOpen {
            guard probability >= tuning.gateOpen else { return .idle }
            isOpen = true
            return .open
        }
        quiet = probability < tuning.gateClose ? quiet + 1 : 0
        if quiet >= tuning.quietFrames {
            quiet = 0
            isOpen = false
            return .close
        }
        return .feed
    }

    mutating func detected(at sample: Int64) {
        reset()
        coolUntil = sample + Self.samples(tuning.cooldown)
    }

    mutating func reset() { quiet = 0; isOpen = false; coolUntil = 0 }

    static func samples(_ seconds: Double) -> Int64 { Int64((seconds * Double(sampleRate)).rounded()) }
}

/// A look's range is on the sample clock, not the caller's tap or the VAD frame clock. The latter only determines
/// when the detector knows a look is due. The gate closing earns one more look: a short utterance may have had none, and
/// someone who talks, says the phrase and then waits for the answer closes the gate between two tail looks (Mac probe,
/// 145 such streams: 26 wakes without that look, 68 with it). With the tail off nothing looks after `stopAfter`.
struct WakeLooks: Sendable {
    static let rowSamples: Int64 = 1_280
    private let first, every, stop, tail, window: Int64
    private var began: Int64?
    private var next: Int64?
    private var last: Int64?

    init(tuning: WakeTuning) {
        let value = tuning.clamped()
        every = WakeGate.samples(value.lookEvery)
        stop = WakeGate.samples(value.stopAfter)
        first = min(stop, WakeGate.samples(value.firstLook))
        tail = WakeGate.samples(value.tailEvery)
        window = WakeGate.samples(value.windowSeconds)
    }

    mutating func begin(at sample: Int64) {
        began = sample
        next = sample + first
        last = nil
    }

    mutating func end() { began = nil; next = nil; last = nil }

    mutating func due(through now: Int64, closing: Bool = false) -> Range<Int64>? {
        guard let began else { return nil }
        let cap = began + stop
        let end: Int64
        if let scheduled = next, scheduled <= now {
            end = scheduled
            next = scheduled < cap ? min(cap, scheduled + every) : (tail == 0 ? nil : scheduled + tail)
        } else if closing, now > began, last != now, now <= cap || (tail > 0 && now - (last ?? began) >= every) {
            end = now
        } else {
            return nil
        }
        last = end
        return max(began, end - window)..<end
    }

    static func event(hit: CtcPhrase.Hit, variant: Int, range: Range<Int64>, threshold: Float, look: Int, lookMs: Int) -> WakeEvent? {
        guard hit.score.isFinite, hit.score >= max(-2, threshold) else { return nil }
        let end = min(range.upperBound, range.lowerBound + Int64(hit.end) * rowSamples)
        return WakeEvent(score: hit.score, phraseEnd: end, variant: variant, look: look, lookMs: lookMs)
    }
}

/// Accumulates arbitrary input chunks into fixed VAD frames and preserves the stream offset across calls.
struct WakeFramer: Sendable {
    let frameSize: Int
    private var pending: [Float] = []
    private(set) var fed: Int64 = 0

    mutating func take(from samples: [Float], offset: inout Int) -> (start: Int64, samples: [Float])? {
        let count = min(frameSize - pending.count, samples.count - offset)
        guard count > 0 else { return nil }
        pending.append(contentsOf: samples[offset..<(offset + count)])
        offset += count
        fed += Int64(count)
        guard pending.count == frameSize else { return nil }
        let frame = pending
        pending = []
        return (fed - Int64(frameSize), frame)
    }

    mutating func reset() { pending = []; fed = 0 }
}
