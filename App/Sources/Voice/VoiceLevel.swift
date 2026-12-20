import Foundation

/// The microphone's loudness for the voice bar's meter. The audio thread feeds every block of samples; the session's
/// tick takes one reading at a time (10 a second at most), so the screen never redraws faster than that. Readings
/// are the RMS since the last look, mapped from -50 dBFS (silent room) to -10 dBFS (close speech) onto 0...1.
final class VoiceLevelMeter: @unchecked Sendable {
    static let floorDB = -50.0
    static let ceilingDB = -10.0

    private let lock = NSLock()
    private var sumOfSquares = 0.0
    private var count = 0
    private var fed = false

    init() {}

    /// True once any samples arrived: a recognizer with a real microphone behind it.
    var hasSamples: Bool { lock.withLock { fed } }

    /// From the audio thread.
    func feed(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        var sum = 0.0
        for sample in samples { sum += Double(sample) * Double(sample) }
        lock.withLock {
            sumOfSquares += sum
            count += samples.count
            fed = true
        }
    }

    /// The level of everything fed since the last call; nil when nothing came.
    func take() -> Double? {
        let (sum, n) = lock.withLock { () -> (Double, Int) in
            defer { sumOfSquares = 0; count = 0 }
            return (sumOfSquares, count)
        }
        guard n > 0 else { return nil }
        return Self.level(rms: (sum / Double(n)).squareRoot())
    }

    static func level(rms: Double) -> Double {
        let db = 20 * log10(max(rms, 1e-7))
        return min(1, max(0, (db - floorDB) / (ceilingDB - floorDB)))
    }
}
