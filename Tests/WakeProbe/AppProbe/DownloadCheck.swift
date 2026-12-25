import Foundation

/// Progress as the app would get it, from whatever thread it comes on.
private final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func add(_ value: Double) { lock.withLock { values.append(value) } }
    var all: [Double] { lock.withLock { values } }
}

extension AppProbe {
    /// The real download into an empty folder: about 104 MB from Hugging Face, cut off part way, then asked for twice at
    /// once. Only when named, because it needs the network.
    func download() async throws {
        let files = FileManager.default, folder = output.appendingPathComponent("tmp/download")
        try? files.removeItem(at: folder)
        func megabytes() -> Double {
            let walker = files.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            return Double((walker?.compactMap { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } } ?? []).reduce(0, +)) / 1e6
        }
        let detector = FluidWakeDetector(modelDirectory: folder), first = Steps(), second = Steps(), clock = ContinuousClock()
        let cut = Task { try await detector.downloadModels { first.add($0) } }
        for _ in 0..<6_000 where (first.all.last ?? 0) < 0.4 { try await Task.sleep(for: .milliseconds(50)) }
        cut.cancel()
        guard case .failure = await cut.result else { throw AppProbeError("the cancelled download finished") }
        let kept = megabytes(), reached = first.all.last ?? 0
        guard !FluidWakeDetector.isInstalled(at: folder) else { throw AppProbeError("a cancelled download counts as installed") }

        let start = clock.now
        async let one: Void = detector.downloadModels { second.add($0) }
        async let two: Void = FluidWakeDetector(modelDirectory: folder).downloadModels { _ in }
        _ = try await (one, two)
        let steps = second.all, seconds = start.duration(to: clock.now).components.seconds
        guard FluidWakeDetector.isInstalled(at: folder), steps.last == 1, zip(steps, steps.dropFirst()).allSatisfy({ $0 <= $1 }) else {
            throw AppProbeError("the second download did not finish, or its progress went back")
        }
        try await detector.prepare(.init(phrase: phrases[0], variants: []), tuning: .standard)
        let resumed = steps.first { $0 > 0.011 } ?? 0
        print("download n=1 cut_at=\(Self.score(Float(reached))) kept_mb=\(Int(kept)) resumed_at=\(Self.score(Float(resumed))) second_s=\(seconds) total_mb=\(megabytes()) prepared=yes")
        try files.removeItem(at: folder)
    }
}
