#if canImport(FluidAudio)
import AVFoundation
import CoreML
import FluidAudio

/// On-device recognition with FluidAudio 0.17.7: `StreamingEouAsrManager` (Parakeet EOU 120M, 160 ms chunks)
/// for streaming text and `VadManager` (Silero) for speech activity, both on the CPU so they keep working with the
/// screen locked (Zone found in-process Neural Engine work fails in the background without a special entitlement).
/// Every call into the models runs in order on one task, so `finish()` never lands inside a `process()`.
///
/// Not tested on a device yet: recognition accuracy, speed on the CPU, memory, model download size and time
/// (docs/voice/app.md, "Not tested on a device").
@MainActor
final class FluidVoiceRecognizer: VoiceRecognizer {
    /// Silero's own default; FluidAudio's segmentation uses 0.85. Needs tuning on a phone.
    nonisolated static let voicedThreshold: Float = 0.5
    /// Room to ask for before the first download (the models' size is not measured yet).
    nonisolated static let downloadBytes: Int64 = 500 * 1_024 * 1_024
    /// How long the model's end-of-utterance has to stand before FluidAudio reports it. FluidAudio's default of
    /// 1280 ms is longer than the Natural hold, so the report could never shorten a turn. Zero passes the model's
    /// own signal on: measured on the Mac with this model on the CPU, it came about 170 to 540 ms after synthetic
    /// speech stopped and never on silence or noise (docs/voice/app.md). The guard is the session's: complete
    /// words and a floor of silence (`VoiceReplyPace.endOfUtteranceFloorMs`).
    /// FluidAudio reports one end per `reset()`. After a pause he talks through, the rest of that utterance gets
    /// no second signal and ends on the silence hold, as before.
    nonisolated static let endOfUtteranceDebounceMs = 0

    enum Failure: LocalizedError {
        case noRoom
        var errorDescription: String? { "There isn't enough space on this iPhone for the voice models." }
    }

    fileprivate enum Command: Sendable { case samples([Float]), finish, reset }

    var onEvent: ((VoiceRecognizerEvent) -> Void)?
    private var asr: StreamingEouAsrManager?
    private var vad: VadManager?
    private var loop: Task<Void, Never>?
    /// The command queue of the running loop; a new one per `start()`, because a stream ends with its consumer.
    private let gate = VoiceFeedGate()
    /// The model's end-of-utterance, set by its callback and passed on by the loop.
    private let endOfUtterance = VoiceSignal()
    /// `finishHeard()`: the loop finishes before it takes the next command.
    private let finishNext = VoiceSignal()

    init() {}

    func prepare(progress: @escaping @MainActor (Double) -> Void) async throws {
        let root = try VoiceModelStore.directory()
        if !VoiceModelStore.isInstalled(at: root), !VoiceModelStore.hasRoom(for: Self.downloadBytes, at: root) { throw Failure.noRoom }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let weights: [Double] = [1, 9]
        let vad = try await VadManager(
            config: VadConfig(computeUnits: .cpuOnly), modelDirectory: root.appendingPathComponent("vad"),
            progressHandler: { update in
                Task { @MainActor in progress(VoiceModelStore.combined(0, of: weights, fraction: update.fractionCompleted)) }
            })
        let asr = StreamingEouAsrManager(configuration: configuration, chunkSize: .ms160,
                                         eouDebounceMs: Self.endOfUtteranceDebounceMs)
        try await asr.loadModels(to: root.appendingPathComponent("parakeet-eou"), configuration: configuration,
                                 progressHandler: { update in
            Task { @MainActor in progress(VoiceModelStore.combined(1, of: weights, fraction: update.fractionCompleted)) }
        })
        // Both callbacks run inside `process`, in audio order. A new word after the end signal means he is still
        // talking, so it takes the signal back before the loop passes it on.
        let endOfUtterance = self.endOfUtterance
        await asr.setPartialCallback { [weak self] text in
            endOfUtterance.set(false)
            Task { @MainActor in self?.onEvent?(.partial(text)) }
        }
        await asr.setEouCallback { _ in endOfUtterance.set(true) }
        self.vad = vad
        self.asr = asr
        progress(1)
    }

    func start() {
        guard loop == nil, let asr, let vad else { return }
        let gate = self.gate, endOfUtterance = self.endOfUtterance, finishNext = self.finishNext
        let commands = gate.open()
        endOfUtterance.set(false)
        finishNext.set(false)
        loop = Task.detached(priority: .userInitiated) { [weak self] in
            var state = await vad.makeStreamState()
            var pending: [Float] = []
            var voiced = false
            var order = VoiceEouOrder()
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            func finish() async throws {
                let text = try await asr.finish()
                await asr.reset()
                endOfUtterance.set(false)
                order.reset()
                await self?.send([.final(text.trimmingCharacters(in: .whitespacesAndNewlines))])
            }
            for await (take, command) in commands where gate.isCurrent(take) {
                do {
                    if finishNext.take() { try await finish() }
                    switch command {
                    case .samples(let samples):
                        if let buffer = Self.buffer(samples, format: format) { _ = try await asr.process(audioBuffer: buffer) }
                        pending += samples
                        while pending.count >= VadManager.chunkSize {
                            let chunk = Array(pending.prefix(VadManager.chunkSize))
                            pending.removeFirst(VadManager.chunkSize)
                            let result = try await vad.processStreamingChunk(chunk, state: state)
                            state = result.state
                            let now = result.probability >= Self.voicedThreshold
                            let ms = VadManager.chunkSize * 1_000 / VadManager.sampleRate
                            var events: [VoiceRecognizerEvent] = now && !voiced
                                ? [.speechStarted, .activity(voiced: true, durationMs: ms)] : [.activity(voiced: now, durationMs: ms)]
                            voiced = now
                            if order.frame(), endOfUtterance.take() { events.append(.endOfUtterance) }
                            await self?.send(events)
                        }
                        // The model's end-of-utterance goes out in audio order with these frames (`VoiceEouOrder`).
                        if endOfUtterance.isSet, order.signalled(latestFrameVoiced: voiced), endOfUtterance.take() {
                            await self?.send([.endOfUtterance])
                        }
                    case .finish:
                        try await finish()
                    case .reset:
                        await asr.reset()
                        endOfUtterance.set(false)
                        order.reset()
                        pending.removeAll()
                        voiced = false
                    }
                } catch {
                    await self?.send([.failed("Speech recognition stopped: \(error.localizedDescription)")])
                    return
                }
            }
        }
    }

    nonisolated func feed(_ samples: [Float]) { gate.send(.samples(samples)) }
    func finishUtterance() { gate.send(.finish) }
    func finishHeard() { finishNext.set(true) }
    func reset() { gate.send(.reset) }

    func forgetWaiting() {
        finishNext.set(false)
        gate.skipWaiting()
        reset()
    }

    func stop() {
        gate.close()
        loop?.cancel()
        loop = nil
        if let asr { Task { await asr.reset() } }
    }

    private func send(_ events: [VoiceRecognizerEvent]) {
        for event in events { onEvent?(event) }
    }

    nonisolated private static func buffer(_ samples: [Float], format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel[0].update(from: $0.baseAddress!, count: samples.count) }
        return buffer
    }
}

/// The running loop's input, usable from the audio thread; nothing goes in while recognition is stopped. A stream cannot be
/// emptied, so each command carries the take it belongs to, and the loop passes over those of an earlier take.
private final class VoiceFeedGate: @unchecked Sendable {
    typealias Sent = (take: Int, command: FluidVoiceRecognizer.Command)
    private let lock = NSLock()
    private var input: AsyncStream<Sent>.Continuation?
    private var take = 0

    func open() -> AsyncStream<Sent> {
        let (commands, input) = AsyncStream.makeStream(of: Sent.self, bufferingPolicy: .unbounded)
        lock.withLock { self.input = input }
        return commands
    }

    func close() {
        lock.withLock {
            input?.finish()
            input = nil
        }
    }

    func send(_ command: FluidVoiceRecognizer.Command) { lock.withLock { _ = input?.yield((take, command)) } }
    func skipWaiting() { lock.withLock { take += 1 } }
    func isCurrent(_ sent: Int) -> Bool { lock.withLock { sent == take } }
}

/// Something the loop has to act on and has not yet. It is set from other actors (FluidAudio calls back from its own), so
/// the flag is locked.
private final class VoiceSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
    /// True once per signal.
    func take() -> Bool {
        lock.withLock {
            defer { value = false }
            return value
        }
    }
}
#endif
