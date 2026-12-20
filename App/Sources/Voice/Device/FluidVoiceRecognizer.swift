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

    init() {}

    func prepare(progress: @escaping @MainActor (Double) -> Void) async throws {
        let root = try VoiceModelStore.directory()
        if !Self.hasModels(in: root), !VoiceModelStore.hasRoom(for: Self.downloadBytes, at: root) { throw Failure.noRoom }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let weights: [Double] = [1, 9]
        let vad = try await VadManager(
            config: VadConfig(computeUnits: .cpuOnly), modelDirectory: root.appendingPathComponent("vad"),
            progressHandler: { update in
                Task { @MainActor in progress(VoiceModelStore.combined(0, of: weights, fraction: update.fractionCompleted)) }
            })
        let asr = StreamingEouAsrManager(configuration: configuration, chunkSize: .ms160)
        try await asr.loadModels(to: root.appendingPathComponent("parakeet-eou"), configuration: configuration,
                                 progressHandler: { update in
            Task { @MainActor in progress(VoiceModelStore.combined(1, of: weights, fraction: update.fractionCompleted)) }
        })
        await asr.setPartialCallback { [weak self] text in
            Task { @MainActor in self?.onEvent?(.partial(text)) }
        }
        self.vad = vad
        self.asr = asr
        progress(1)
    }

    func start() {
        guard loop == nil, let asr, let vad else { return }
        let (commands, input) = AsyncStream.makeStream(of: Command.self, bufferingPolicy: .unbounded)
        gate.input = input
        loop = Task.detached(priority: .userInitiated) { [weak self] in
            var state = await vad.makeStreamState()
            var pending: [Float] = []
            var voiced = false
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            for await command in commands {
                do {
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
                            await self?.send(now && !voiced ? [.speechStarted, .activity(voiced: true, durationMs: ms)]
                                                            : [.activity(voiced: now, durationMs: ms)])
                            voiced = now
                        }
                    case .finish:
                        let text = try await asr.finish()
                        await asr.reset()
                        await self?.send([.final(text.trimmingCharacters(in: .whitespacesAndNewlines))])
                    case .reset:
                        await asr.reset()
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

    nonisolated func feed(_ samples: [Float]) { gate.input?.yield(.samples(samples)) }
    func finishUtterance() { gate.input?.yield(.finish) }
    func reset() { gate.input?.yield(.reset) }

    func stop() {
        gate.input?.finish()
        gate.input = nil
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

    private static func hasModels(in root: URL) -> Bool {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return false }
        return walker.contains { ($0 as? URL)?.pathExtension == "mlmodelc" }
    }
}

/// The running loop's input, readable from the audio thread; nil while recognition is stopped.
private final class VoiceFeedGate: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AsyncStream<FluidVoiceRecognizer.Command>.Continuation?
    var input: AsyncStream<FluidVoiceRecognizer.Command>.Continuation? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
#endif
