import Foundation

/// What the recognizer reports while voice mode listens.
enum VoiceRecognizerEvent: Equatable, Sendable {
    /// One voice-activity frame: speech or not, and how long the frame was.
    case activity(voiced: Bool, durationMs: Int)
    /// Speech began after silence. While the phone speaks, this is where barge-in starts.
    case speechStarted
    /// The words so far in the current utterance.
    case partial(String)
    /// The model's own end-of-utterance signal: it reads him as finished. A hint for the endpoint
    /// (`VoiceEndpointTracker`), never the end itself: the session still decides and asks for `.final`.
    case endOfUtterance
    /// The utterance is over: its final text (empty when nothing was understood).
    case final(String)
    /// Recognition stopped working.
    case failed(String)
}

/// Puts the model's end-of-utterance signal in audio order with the voice-activity frames. The recognizer hears
/// 160 ms chunks and voice activity 256 ms frames, so the signal can come before the frame that holds the last of
/// his speech. Sent as it came, that late voiced frame would read as speech resuming and cancel it.
struct VoiceEouOrder: Equatable {
    private(set) var held = false

    /// The model signalled an end. True: pass it on now, the latest frame already reads as silence. False: it
    /// waits for the next frame, the one that covers where the speech stopped.
    mutating func signalled(latestFrameVoiced: Bool) -> Bool {
        held = latestFrameVoiced
        return !latestFrameVoiced
    }

    /// A voice-activity frame went out. True: the waiting signal goes out right after it.
    mutating func frame() -> Bool {
        defer { held = false }
        return held
    }

    mutating func reset() { held = false }
}

/// On-device streaming recognition (docs/voice/CONTRACT.md "Phone behavior": nothing he says leaves the phone as
/// audio). `FluidVoiceRecognizer` is the device one; `ScriptedVoiceRecognizer` plays a script for tests and the
/// simulator demo. The session decides when an utterance ends (`VoiceEndpointTracker`) and calls
/// `finishUtterance()`; the recognizer answers with `.final`.
@MainActor
protocol VoiceRecognizer: AnyObject {
    var onEvent: ((VoiceRecognizerEvent) -> Void)? { get set }
    /// Downloads the models the first time and loads them. `progress` runs from 0 to 1.
    func prepare(progress: @escaping @MainActor (Double) -> Void) async throws
    func start()
    /// 16 kHz mono samples, from the audio thread.
    nonisolated func feed(_ samples: [Float])
    /// The session's endpoint fired: finish this utterance and report `.final`.
    func finishUtterance()
    /// The same for a recognizer that is behind: it finishes with what it has heard so far, before the audio that still waits.
    func finishHeard()
    /// Forget the current utterance without a final.
    func reset()
    /// The same, and everything it was given and has not heard yet: the next samples are the first it hears.
    func forgetWaiting()
    func stop()
}

extension VoiceRecognizer {
    func finishHeard() { finishUtterance() }
    func forgetWaiting() { reset() }
}

/// Where voice models live: Application Support (not Caches, so iOS does not purge them mid-session), excluded
/// from backup. Adapted from Zone's `ModelProvisioner`, which keeps Moonshine's models the same way and checks
/// free space before a download.
enum VoiceModelStore {
    /// Room to leave on the phone beyond the download itself.
    static let spareBytes: Int64 = 200 * 1_024 * 1_024
    /// What the first start downloads, for the question before it: the compiled models FluidAudio 0.17.7 fetches,
    /// summed from the repositories' file listings on 2026-12-19 (Parakeet EOU 120M at 160 ms, about 225 MB;
    /// Silero VAD, about 1 MB). Not measured on a phone.
    static let downloadEstimateBytes: Int64 = 230_000_000

    /// Where the models live, without creating anything.
    static func location(_ fileManager: FileManager = .default) -> URL? {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Voice/Models", isDirectory: true)
    }

    static func directory(_ fileManager: FileManager = .default) throws -> URL {
        let support = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var directory = support.appendingPathComponent("Voice/Models", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return directory
    }

    /// True when compiled models are on the phone, so a start loads them instead of downloading.
    static func isInstalled(at root: URL? = location()) -> Bool {
        guard let root, let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return false }
        return walker.contains { ($0 as? URL)?.pathExtension == "mlmodelc" }
    }

    /// Bytes the models take on the phone (0 when none).
    static func bytesOnDisk(at root: URL? = location()) -> Int64 {
        guard let root, let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    /// Deletes every model. The next start asks again before downloading.
    static func deleteAll(at root: URL? = location()) throws {
        guard let root, FileManager.default.fileExists(atPath: root.path) else { return }
        try FileManager.default.removeItem(at: root)
    }

    /// True when the volume can take `bytes` more and still keep `spareBytes` free.
    static func hasRoom(for bytes: Int64, at url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let available = values.volumeAvailableCapacityForImportantUsage else { return true }
        return available >= bytes + spareBytes
    }

    /// Overall progress across downloads done one after another, each with its share of the whole.
    static func combined(_ step: Int, of weights: [Double], fraction: Double) -> Double {
        let total = weights.reduce(0, +)
        guard total > 0, weights.indices.contains(step) else { return 1 }
        let before = weights[..<step].reduce(0, +)
        return min(1, max(0, (before + weights[step] * min(1, max(0, fraction))) / total))
    }
}

/// A recognizer driven from outside: the tests' fake and the simulator demo's microphone (`-HMDemoVoice 1`, see
/// VoiceDemoScript). `emit` plays an event as if the models heard it; `willHear` sets the text the next
/// `finishUtterance()` reports as `.final`.
@MainActor
final class ScriptedVoiceRecognizer: VoiceRecognizer {
    var onEvent: ((VoiceRecognizerEvent) -> Void)?
    private(set) var started = false
    private(set) var prepared = false
    private(set) var finishes = 0
    private(set) var resets = 0
    var prepareError: Error?
    var prepareSteps: [Double] = [0, 0.5, 1]
    /// A pause between progress steps, so a screen can show the download (the demo uses 300 ms).
    var prepareDelayMs = 0
    private var pendingText: String?

    init() {}

    func prepare(progress: @escaping @MainActor (Double) -> Void) async throws {
        for value in prepareSteps {
            progress(value)
            await Task.yield()  // lets a screen (or a test) see each step
            if prepareDelayMs > 0, value < 1 { try? await Task.sleep(for: .milliseconds(prepareDelayMs)) }
        }
        if let prepareError { throw prepareError }
        prepared = true
    }

    func start() { started = true }
    nonisolated func feed(_ samples: [Float]) {}
    func stop() { started = false }

    func reset() {
        resets += 1
        pendingText = nil
    }

    func emit(_ event: VoiceRecognizerEvent) { onEvent?(event) }

    func willHear(_ text: String) { pendingText = text }

    func finishUtterance() {
        finishes += 1
        let text = pendingText ?? ""
        pendingText = nil
        onEvent?(.final(text))
    }
}
