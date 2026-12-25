import Foundation

/// What happened to the audio session underneath voice mode.
enum VoiceAudioEvent: Equatable, Sendable {
    /// iOS took the microphone and speaker (a call, an alarm, Siri). The engine is stopped.
    case interruptionBegan
    /// The interruption is over. `shouldResume` is iOS's hint that the app may take audio back.
    case interruptionEnded(shouldResume: Bool)
    /// Headphones came or went, Bluetooth connected, or the engine's format changed. The engine restarted itself.
    case routeChanged
    /// The engine could not start again after a route change or reset.
    case failed(String)
}

/// Which way the audio goes. Both keep capture and playback in one voice-processed engine.
enum VoiceAudioRoute: Equatable, Sendable {
    /// A Bluetooth headset (HFP) when one is connected, otherwise the loudspeaker, never the earpiece.
    case automatic
    /// The loudspeaker even with a headset connected.
    case speaker
}

/// Ordered AVAudioSession writes for a duplex graph. A borrower leaves the session alone, including on retries
/// and teardown. Use raw I/O while borrowing: the voice-processing unit can change the session's mode.
struct VoiceAudioSessionPlan {
    enum Mode { case standard, voiceChat, spokenAudio }
    enum Option { case defaultToSpeaker, allowBluetoothA2DP, allowBluetoothHFP }
    enum Input { case builtIn, systemDefault }
    enum Call: Equatable {
        case setPlayAndRecord(Mode, Set<Option>)
        case setPreferredIOBufferDuration(TimeInterval)
        case activate
        case overrideOutput(VoiceAudioRoute)
        case setPreferredInput(Input)
        case deactivateNotifyingOthers
    }

    let borrowed: Bool
    let echoCancellation: Bool
    let headsetMicrophone: Bool
    let route: VoiceAudioRoute
    /// The microphone's samples come from the base hold's own input (docs/voice/STANDBY.md, section 8): the engine
    /// only plays. Such a session is a borrower even if the hold has just ended.
    var handedIn = false

    var installsTap: Bool { !handedIn }
    private var leavesSessionAlone: Bool { borrowed || handedIn }
    var enableVoiceProcessing: Bool { !leavesSessionAlone && echoCancellation }
    var start: [Call] {
        guard !leavesSessionAlone else { return [] }
        var options: Set<Option> = [.defaultToSpeaker, .allowBluetoothA2DP]
        if headsetMicrophone { options.insert(.allowBluetoothHFP) }
        return [
            .setPlayAndRecord(headsetMicrophone && echoCancellation ? .voiceChat : .standard, options),
            .setPreferredIOBufferDuration(0.02), .activate, .overrideOutput(route),
            .setPreferredInput(headsetMicrophone && route != .speaker ? .systemDefault : .builtIn)
        ]
    }

    /// Voice I/O can select voiceChat implicitly. Restore the A2DP-only recipe if it did, before rendering.
    func afterGraphSetup(modeIsDefault: @autoclosure () -> Bool, hasHFP: @autoclosure () -> Bool) -> [Call] {
        guard !leavesSessionAlone, !headsetMicrophone, !modeIsDefault() || hasHFP() else { return [] }
        return start
    }

    var stop: [Call] { Self.stop(borrowed: leavesSessionAlone) }

    static func recorderStart(borrowed: Bool) -> [Call] {
        borrowed ? [] : [.setPlayAndRecord(.spokenAudio, [.defaultToSpeaker, .allowBluetoothHFP]), .activate]
    }

    static func stop(borrowed: Bool) -> [Call] { borrowed ? [] : [.deactivateNotifyingOthers] }
}

/// Where reply playback is now: the utterance coming out of the speaker and how much of it has played.
struct VoicePlaybackPosition: Equatable, Sendable {
    var utteranceID: String
    var playedMs: Int
}

/// The audio side of voice mode (docs/voice/CONTRACT.md "Phone behavior"): one engine for capture and playback
/// with voice processing on, so the phone does not hear itself. `VoiceAudioEngine` is the device one; tests and
/// the simulator demo use fakes. Called on the main actor.
@MainActor
protocol VoiceAudio: AnyObject {
    /// 16 kHz mono samples from the microphone, delivered off the main thread as they arrive.
    var onSamples: (@Sendable ([Float]) -> Void)? { get set }
    /// False when the samples are handed to the session (`VoiceHandedAudio`): no tap, no session call, play only.
    var capturesMicrophone: Bool { get set }
    var onEvent: ((VoiceAudioEvent) -> Void)? { get set }
    var isRunning: Bool { get }
    /// False for raw I/O on a borrowed session. Voice mode then closes its mic while replies play.
    var allowsEchoCancellation: Bool { get }
    /// Starts the engine, activating the session if no other owner holds it.
    func start(route: VoiceAudioRoute) throws
    /// Stops the engine and releases any session it owns.
    func stop()
    /// Marks where an utterance's audio begins in the queue (`sentence_start`).
    func beginUtterance(_ id: String)
    /// Queues 24 kHz s16le mono PCM for the utterance begun last.
    func enqueue(pcm: Data)
    /// The next sentence, turn end, or a complete local clip marks the end of this utterance's input.
    func finishUtterance()
    /// Drops everything not yet played, at once.
    func dropQueued()
    /// Nil when nothing is playing.
    var position: VoicePlaybackPosition? { get }
    /// Includes audio waiting for the engine to resume, not just what is playing now.
    var hasQueuedAudio: Bool { get }
}

extension VoiceAudio {
    var capturesMicrophone: Bool { get { true } set {} }
    var allowsEchoCancellation: Bool { true }
    var hasQueuedAudio: Bool { position != nil }
    func finishUtterance() {}
}

/// Build a quarter second of lead at the start, once per utterance. If it later runs dry, play the next chunk
/// immediately instead of adding a fresh prefill delay on top of the network stall.
struct VoiceUtterancePrefill {
    static let startFrames = 6_000 // 250 ms at 24 kHz
    private(set) var frames = 0
    private(set) var finished = false
    var ready: Bool { finished || frames >= Self.startFrames }

    mutating func receive(_ count: Int) { if !ready { frames += count } }
    mutating func finish() { finished = true }
}

/// A decoded chunk and its source offset, unchanged by a new engine's player timeline.
struct VoiceQueuedPCM {
    let utteranceID: String
    var offset: Int
    var samples: ArraySlice<Float>

    func position(after frames: Int) -> VoicePlaybackPosition {
        VoicePlaybackPosition(utteranceID: utteranceID, playedMs: (offset + frames) / 24)
    }
}

/// Retains source audio until the player acknowledges it. A restart slices only the rendered prefix; untouched
/// buffers keep their full data and utterance offsets. Start and end are in this generation's player timeline.
struct VoiceScheduledPCM {
    let pcm: VoiceQueuedPCM
    let start: Int
    var end: Int { start + pcm.samples.count }

    func rendered(at frame: Int) -> Int { min(max(0, frame - start), pcm.samples.count) }

    func remainder(at frame: Int) -> VoiceQueuedPCM? {
        let played = rendered(at: frame)
        guard played < pcm.samples.count else { return nil }
        var tail = pcm
        tail.offset += played
        tail.samples = pcm.samples.dropFirst(played)
        return tail
    }
}

/// A tap can retain the previous callback for one more block. Closing this take before queuing `finish`
/// orders all admitted samples before the final and keeps stale callbacks out of the next take.
final class VoiceCaptureLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = true

    func admit(_ work: () -> Void) {
        lock.withLock { if isOpen { work() } }
    }

    func close() { lock.withLock { isOpen = false } }
}

/// Microphone audio another part of the app records and hands to the session (docs/voice/STANDBY.md, section 8): 16 kHz
/// mono samples in order. Nothing is read before `begin`, so what he says while the session gets ready waits in the
/// stream. From then on one task reads every block once, in order, and passes it to `sink`. There is no sink while the
/// microphone is closed: that block is gone, so what the phone heard of its own reply is never listened to later.
final class VoiceHandedAudio: @unchecked Sendable {
    typealias Sink = @Sendable ([Float]) -> Void
    /// The first block can hold seconds. The recognizer finishes an utterance only between two blocks, and it tells all the
    /// words of a block before it tells who talked when, so a long one is passed on in pieces: 160 ms, what it takes at a time.
    static let pieceSamples = 2_560

    private let lock = NSLock()
    /// Nil once stopped. Letting go of it tells whoever records that nobody listens, also when nothing was ever read.
    private var stream: AsyncStream<[Float]>?
    private var taker: Sink?
    private var reader: Task<Void, Never>?
    private var read = 0
    private var taken = 0

    init(_ stream: AsyncStream<[Float]>) { self.stream = stream }

    var sink: Sink? {
        get { lock.withLock { taker } }
        set { lock.withLock { taker = newValue } }
    }
    /// Samples read from the stream so far, and how many of them a sink got.
    var readSamples: Int { lock.withLock { read } }
    var takenSamples: Int { lock.withLock { taken } }

    /// `ended` runs when the stream is over without `stop()`: whoever records has lost the microphone.
    func begin(ended: @escaping @MainActor () -> Void) {
        guard let stream = lock.withLock({ stream }) else { return }
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            for await samples in stream { self?.pass(samples) }
            guard !Task.isCancelled else { return }
            await ended()
        }
        lock.withLock { reader = task }
    }

    func stop() {
        let (task, unread) = lock.withLock { () -> (Task<Void, Never>?, AsyncStream<[Float]>?) in
            defer { (reader, taker, stream) = (nil, nil, nil) }
            return (reader, stream)
        }
        task?.cancel()
        withExtendedLifetime(unread) {}  // let go here, not under the lock: that calls the recorder
    }

    private func pass(_ samples: [Float]) {
        for start in stride(from: 0, to: samples.count, by: Self.pieceSamples) {
            let piece = Array(samples[start..<min(start + Self.pieceSamples, samples.count)])
            let sink = lock.withLock { () -> Sink? in
                if taker != nil { taken += piece.count }
                return taker
            }
            sink?(piece)
        }
        lock.withLock { read += samples.count }
    }
}

/// "I heard you": two short soft notes, made here so there is no sound file. 24 kHz s16le mono, like a reply, so the
/// session's own player plays them.
enum VoiceEarcon {
    static let utteranceID = "earcon"
    static let notes: [(hz: Double, ms: Int)] = [(659.26, 90), (987.77, 150)]  // E5, B5
    /// "I heard you, but I can't": the same two notes falling, and a little slower.
    static let cannotNotes: [(hz: Double, ms: Int)] = [(987.77, 110), (659.26, 190)]
    static let peak = 0.12
    static let durationMs = notes.reduce(0) { $0 + $1.ms }
    static let pcm = notes.reduce(into: Data()) { $0.append(note($1.hz, ms: $1.ms)) }
    static let cannotMs = cannotNotes.reduce(0) { $0 + $1.ms }
    static let cannotPCM = cannotNotes.reduce(into: Data()) { $0.append(note($1.hz, ms: $1.ms)) }

    /// Up in 8 ms and down to nothing by its end, so neither edge clicks.
    private static func note(_ hz: Double, ms: Int) -> Data {
        let count = ms * 24
        var out = Data(capacity: count * 2)
        for index in 0..<count {
            let rise = min(1, Double(index) / 192), left = Double(count - 1 - index) / Double(count)
            let value = peak * rise * left * left * sin(2 * .pi * hz * Double(index) / 24_000)
            withUnsafeBytes(of: Int16((value * 32_767).rounded()).littleEndian) { out.append(contentsOf: $0) }
        }
        return out
    }
}

/// One of those two sounds, on a player of its own: only that is needed for it, no voice session, no Mac and no speech
/// models. The player makes no session call and is gone when the sound is over.
@MainActor
final class VoiceSound {
    private let player: VoiceAudio, clock: VoiceClock
    /// A player that never reports the end holds nothing up for long.
    private let latest: Int
    private var over = false

    /// Handed to the player before this returns. Nil when there is no player, or it cannot start: then there is no sound.
    init?(_ pcm: Data, on player: VoiceAudio?, _ clock: VoiceClock) {
        guard let player else { return nil }
        (self.player, self.clock, latest) = (player, clock, clock.nowMs + pcm.count / 48 + 1_000)
        player.capturesMicrophone = false
        do { try player.start(route: .automatic) } catch {
            player.stop()
            return nil
        }
        player.beginUtterance(VoiceEarcon.utteranceID)
        player.enqueue(pcm: pcm)
        player.finishUtterance()
    }

    /// Returns when it has left the speaker, or at once when it is not wanted any more.
    func toEnd(while wanted: () -> Bool = { true }) async {
        while !over, player.hasQueuedAudio, clock.nowMs < latest, wanted() {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                clock.schedule(afterMs: 20) { done.resume() }
            }
        }
        stop()
    }

    func stop() {
        guard !over else { return }
        over = true
        player.stop()
    }
}

/// A player that says when the utterance coming out of the speaker changes (a piece starts, or the queue runs dry:
/// nil), at the moment it happens and in order, even if the session is slow to look. The session then needs no
/// polling to show each piece's caption. The demo player does this; the device engine is still read on the tick.
@MainActor
protocol VoicePlaybackReporting: VoiceAudio {
    var onPlayback: ((VoicePlaybackPosition?) -> Void)? { get set }
}

/// Bookkeeping for the playback queue, in the player's own timeline (frames since it last started): where each
/// queued piece starts and which utterance it belongs to, so "now" can be named as an utterance and the time
/// played of it. A piece queued after the queue ran dry starts at "now", not at the end of the last one. Pure,
/// so it is tested on its own.
struct VoicePlaybackLedger: Equatable {
    struct Segment: Equatable {
        var utteranceID: String
        var startFrame: Int
        var frames: Int
        /// Frames of the same utterance queued before this piece.
        var offset: Int
    }

    let sampleRate: Int
    private(set) var segments: [Segment] = []
    private var currentUtterance: String?

    init(sampleRate: Int = 24_000) { self.sampleRate = sampleRate }

    /// The frame where the queue runs out.
    var queueEnd: Int { segments.last.map { $0.startFrame + $0.frames } ?? 0 }

    mutating func begin(_ utteranceID: String) { currentUtterance = utteranceID }

    /// Files `frames` more frames for the utterance begun last (audio before any utterance is filed under "").
    /// Returns the frame they start at.
    @discardableResult
    mutating func append(frames: Int, nowFrame: Int) -> Int {
        let start = max(queueEnd, nowFrame)
        guard frames > 0 else { return start }
        let id = currentUtterance ?? ""
        let offset = segments.last.map { $0.utteranceID == id ? $0.offset + $0.frames : 0 } ?? 0
        segments.append(Segment(utteranceID: id, startFrame: start, frames: frames, offset: offset))
        if segments.count > 512 { segments.removeFirst(segments.count - 512) }
        return start
    }

    /// The utterance playing at `nowFrame` and how much of it has played. Nil before the first piece and once
    /// everything queued has played.
    func position(at nowFrame: Int) -> VoicePlaybackPosition? {
        guard nowFrame < queueEnd, let index = segments.lastIndex(where: { $0.startFrame <= nowFrame }) else { return nil }
        let segment = segments[index]
        let into = min(nowFrame - segment.startFrame, segment.frames)
        return VoicePlaybackPosition(utteranceID: segment.utteranceID,
                                     playedMs: (segment.offset + into) * 1_000 / sampleRate)
    }

    func isDrained(at nowFrame: Int) -> Bool { nowFrame >= queueEnd }

    /// Everything queued is gone: dropped, or the player restarted its timeline.
    mutating func clear() { segments.removeAll() }
}

/// Turns the stream's PCM payloads (s16le) into Float samples, carrying an odd trailing byte into the next payload.
struct VoicePCMDecoder: Equatable {
    private var carry: UInt8?

    mutating func decode(_ data: Data) -> [Float] {
        var bytes = [UInt8]()
        bytes.reserveCapacity(data.count + 1)
        if let carry { bytes.append(carry) }
        bytes.append(contentsOf: data)
        carry = bytes.count % 2 == 1 ? bytes.removeLast() : nil
        var samples = [Float](repeating: 0, count: bytes.count / 2)
        for index in samples.indices {
            let value = Int16(bitPattern: UInt16(bytes[2 * index]) | UInt16(bytes[2 * index + 1]) << 8)
            samples[index] = Float(value) / 32_768
        }
        return samples
    }

    mutating func reset() { carry = nil }
}
