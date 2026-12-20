#if os(iOS)
import AVFoundation
#if canImport(ZoneCoreVoice)
import ZoneCoreVoice
#endif

/// The device audio for voice mode: one `AVAudioEngine` for capture and playback with voice processing on,
/// so the echo canceller hears what the phone plays and keeps it out of the microphone. Adapted from Zone's
/// `AudioCaptureEngine` (tap, 16 kHz conversion, interruption and route-change handling, the stall watch with
/// `InterruptionPolicy.inputStallThreshold`), plus a player for the bridge's 24 kHz s16le replies.
///
/// It reports playback as it happens (`VoicePlaybackReporting`): each piece's start and the queue running dry, from
/// the player's played-back callbacks, in order, on the main actor, so a stalled main thread or a very short piece
/// cannot skip a caption.
///
/// Not tested on a device yet: echo cancellation quality, Bluetooth routes, lock-screen behavior and the played-back
/// callbacks' timing (docs/voice/app.md, "Not tested on a device").
@MainActor
final class VoiceAudioEngine: VoiceAudio, VoicePlaybackReporting {
    nonisolated static let captureFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                                         channels: 1, interleaved: false)!
    private static let playbackFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000,
                                                      channels: 1, interleaved: false)!

    var onSamples: (@Sendable ([Float]) -> Void)? {
        didSet { capture.sink = onSamples }
    }
    var onEvent: ((VoiceAudioEvent) -> Void)?
    var onPlayback: ((VoicePlaybackPosition?) -> Void)?
    private(set) var isRunning = false
    var playbackGain: Float = 1 { didSet { player.volume = playbackGain } }

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let capture = VoiceCaptureTap(target: VoiceAudioEngine.captureFormat)
    private var ledger = VoicePlaybackLedger(sampleRate: 24_000)
    private var decoder = VoicePCMDecoder()
    private var route: VoiceAudioRoute = .automatic
    private var tapInstalled = false
    private var observers: [NSObjectProtocol] = []
    private var stallWatch: Task<Void, Never>?
    private var configurationRetry: Task<Void, Never>?
    private let diagnostics: VoiceDiagnostics?
    /// Pieces scheduled on the player and not played back yet, in order. `epoch` changes whenever the player's queue
    /// is thrown away, so a callback from a dropped buffer is ignored.
    private var pieces: [VoicePlaybackPosition] = []
    private var epoch = 0
    private var lastReported: VoicePlaybackPosition?
    #if DEBUG && targetEnvironment(simulator)
    private var probeFile: AVAudioFile?
    private var probeTapInstalled = false
    #endif

    init(diagnostics: VoiceDiagnostics? = nil) { self.diagnostics = diagnostics }

    /// Asks for the microphone once; false when he said no before (Settings > Privacy > Microphone).
    static func requestMicrophone() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func start(route: VoiceAudioRoute) throws {
        self.route = route
        try Self.configureSession(route)
        let initial = observers.isEmpty
        recordRoute(initial: initial)
        if !engine.attachedNodes.contains(player) {
            engine.attach(player)
            // Voice processing links input and output: the canceller's reference is what this engine plays.
            try engine.inputNode.setVoiceProcessingEnabled(true)
        }
        connectPlayback()
        try installTap()
        engine.prepare()
        try engine.start()
        player.play()
        isRunning = true
        diagnostics?.count(.engineStarts)
        #if DEBUG
        let audioSession = AVAudioSession.sharedInstance()
        NSLog("HMVoice engine started isRunning=%@ engine=%@ output=%@ input=%@ volume=%.2f", String(isRunning),
              String(engine.isRunning), audioSession.currentRoute.outputs.map(\.portType.rawValue).joined(separator: ","),
              audioSession.currentRoute.inputs.map(\.portType.rawValue).joined(separator: ","), audioSession.outputVolume)
        #endif
        if observers.isEmpty { observe() }
        startStallWatch()
    }

    func stop() {
        stallWatch?.cancel()
        configurationRetry?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        player.stop()
        #if DEBUG && targetEnvironment(simulator)
        removeProbeTap()
        probeFile = nil
        #endif
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        engine.stop()
        ledger.clear()
        decoder.reset()
        forgetPieces()
        isRunning = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func beginUtterance(_ id: String) {
        ledger.begin(id)
        decoder.reset()
    }

    func enqueue(pcm: Data) {
        guard isRunning, engine.isRunning else {
            diagnostics?.count(.enqueueDroppedNotRunning)
            #if DEBUG
            NSLog("HMVoice enqueue dropped bytes=%d isRunning=%@ engine=%@", pcm.count, String(isRunning), String(engine.isRunning))
            #endif
            return
        }
        let samples = decoder.decode(pcm)
        #if DEBUG
        NSLog("HMVoice PCM decoded bytes=%d samples=%d isRunning=%@ engine=%@ playing=%@ renderFrame=%@", pcm.count,
              samples.count, String(isRunning), String(engine.isRunning), String(player.isPlaying), String(describing: nowFrame))
        #endif
        let frameCount = samples.count
        guard frameCount > 0 else { return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: Self.playbackFormat, frameCapacity: AVAudioFrameCount(frameCount)),
              let channel = buffer.floatChannelData else { diagnostics?.problem(.audioBuffer); return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel[0].update(from: $0.baseAddress!, count: samples.count) }
        ledger.append(frames: samples.count, nowFrame: nowFrame ?? ledger.queueEnd)
        guard let segment = ledger.segments.last else { return }
        let piece = VoicePlaybackPosition(utteranceID: segment.utteranceID, playedMs: segment.offset * 1_000 / 24_000)
        let startsNow = pieces.isEmpty
        pieces.append(piece)
        let token = epoch
        diagnostics?.scheduledFrames += frameCount
        // Called on an audio thread once the buffer has been heard (or the player stopped); main-queue hops keep order.
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.playedBack(token, frames: frameCount) } }
        }
        #if DEBUG
        NSLog("HMVoice buffer scheduled samples=%d volume=%.2f", samples.count, player.volume)
        #endif
        if startsNow { report(piece) }
    }

    /// One buffer finished: the next piece starts (reported when it begins another utterance), or the queue ran dry.
    private func playedBack(_ token: Int, frames: Int) {
        guard token == epoch, !pieces.isEmpty else { return }
        diagnostics?.playedFrames += frames
        #if DEBUG
        NSLog("HMVoice played-back callback samples=%d isRunning=%@ engine=%@", frames, String(isRunning), String(engine.isRunning))
        #endif
        pieces.removeFirst()
        report(pieces.first)
    }

    private func report(_ position: VoicePlaybackPosition?) {
        guard position?.utteranceID != lastReported?.utteranceID else { return }
        lastReported = position
        onPlayback?(position)
    }

    /// The player's queue is gone (dropped, stopped, interrupted, restarted): forget it without a report; the session
    /// already knows playback stopped.
    private func forgetPieces() {
        epoch += 1
        pieces.removeAll()
        lastReported = nil
    }

    func dropQueued() {
        // Stopping the player node drops every scheduled buffer at once and restarts its timeline.
        forgetPieces()
        player.stop()
        ledger.clear()
        decoder.reset()
        if isRunning { player.play() }
    }

    var position: VoicePlaybackPosition? {
        guard let now = nowFrame else { return nil }
        return ledger.position(at: now)
    }

    /// The local output check waits for the live graph, not just for `start()` to return.
    var renderFrame: Int? { engine.isRunning ? nowFrame : nil }

    /// Frames the player has rendered since it last started; nil while it is not running.
    private var nowFrame: Int? {
        guard isRunning, let render = player.lastRenderTime,
              let time = player.playerTime(forNodeTime: render) else { return nil }
        return Int(time.sampleTime)
    }

    // MARK: session and tap

    private func connectPlayback() {
        let mixer = engine.mainMixerNode
        let output = engine.outputNode
        #if DEBUG && targetEnvironment(simulator)
        removeProbeTap()
        #endif
        // A hardware format change stops the engine but can leave its connections on the old format.
        // Rebuild the playback edges after voice processing is configured and on each restart.
        engine.disconnectNodeOutput(player)
        engine.disconnectNodeOutput(mixer)
        engine.connect(mixer, to: output, format: nil)
        engine.connect(player, to: mixer, format: Self.playbackFormat)
        #if DEBUG && targetEnvironment(simulator)
        installProbeTap(mixer)
        #endif
    }

    #if DEBUG && targetEnvironment(simulator)
    private func installProbeTap(_ mixer: AVAudioMixerNode) {
        guard VoiceSimulatorProbe.utterance != nil,
              UserDefaults.standard.bool(forKey: "HMVoiceProbeMixer") else { return }
        let format = mixer.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        do {
            if probeFile == nil {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice-mixer-probe.wav")
                var settings = format.settings
                settings[AVLinearPCMBitDepthKey] = 16
                settings[AVLinearPCMIsFloatKey] = false
                probeFile = try AVAudioFile(forWriting: url, settings: settings,
                                            commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            }
            guard let file = probeFile, file.processingFormat == format else {
                NSLog("HMVoice probe mixer format changed; WAV capture incomplete")
                return
            }
            mixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                do { try file.write(from: buffer) }
                catch { NSLog("HMVoice probe mixer write failed: %@", error.localizedDescription) }
            }
            probeTapInstalled = true
        } catch { NSLog("HMVoice probe mixer open failed: %@", error.localizedDescription) }
    }

    private func removeProbeTap() {
        guard probeTapInstalled else { return }
        engine.mainMixerNode.removeTap(onBus: 0)
        probeTapInstalled = false
    }

    func injectPlaybackConfigurationChange() {
        guard engine.isRunning else { return }
        NSLog("HMVoice probe injecting a stopped-engine configuration change")
        engine.pause()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }
    #endif

    private static func configureSession(_ route: VoiceAudioRoute) throws {
        let session = AVAudioSession.sharedInstance()
        // .voiceChat turns on the system's echo cancellation and gain control for this session; HFP lets a
        // Bluetooth headset be both microphone and speaker. No .mixWithOthers: voice mode owns the audio.
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try? session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)
        try session.overrideOutputAudioPort(route == .speaker ? .speaker : .none)
    }

    private func installTap() throws {
        let input = engine.inputNode
        if tapInstalled { input.removeTap(onBus: 0); tapInstalled = false }
        let format = input.outputFormat(forBus: 0)
        // Mid-switch (AirPods connecting) the input can report 0 Hz; a tap with that format raises.
        guard format.sampleRate > 0, format.channelCount > 0 else { throw VoiceAudioError.inputNotReady }
        capture.reset()
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [capture] buffer, _ in capture.process(buffer) }
        tapInstalled = true
    }

    // MARK: interruptions and route changes (Zone's AudioCaptureEngine, adapted)

    private func recordRoute(initial: Bool) {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute
        diagnostics?.route(input: route.inputs.map { VoiceDiagnostics.port($0.portType) },
                           output: route.outputs.map { VoiceDiagnostics.port($0.portType) },
                           volume: VoiceDiagnostics.volume(session), initial: initial)
        #if DEBUG
        NSLog("HMVoice route initial=%@ output=%@ input=%@ volume=%.2f", String(initial),
              route.outputs.map(\.portType.rawValue).joined(separator: ","), route.inputs.map(\.portType.rawValue).joined(separator: ","),
              session.outputVolume)
        #endif
    }

    private func observe() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            let info = note.userInfo ?? [:]
            let type = (info[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let options = AVAudioSession.InterruptionOptions(rawValue: info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated { self?.handleInterruption(type, shouldResume: options.contains(.shouldResume)) }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.diagnostics?.count(.configurationChanges)
                self?.handleConfigurationChange(attempt: 0)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recordRoute(initial: false) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaReset() }
        })
    }

    private func handleInterruption(_ type: AVAudioSession.InterruptionType?, shouldResume: Bool) {
        switch type {
        case .began:
            stallWatch?.cancel()
            configurationRetry?.cancel()
            isRunning = false
            ledger.clear()
            forgetPieces()
            onEvent?(.interruptionBegan)
        case .ended:
            onEvent?(.interruptionEnded(shouldResume: shouldResume))
        default:
            break
        }
    }

    /// A route or format change stops the engine: reinstall the tap for the new format and start again.
    private func handleConfigurationChange(attempt: Int) {
        #if DEBUG
        NSLog("HMVoice configuration change attempt=%d isRunning=%@ engine=%@ output=%@", attempt, String(isRunning),
              String(engine.isRunning), AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue).joined(separator: ","))
        #endif
        guard isRunning, !engine.isRunning else { return }
        configurationRetry?.cancel()
        ledger.clear()
        forgetPieces()
        do {
            connectPlayback()
            try installTap()
            try engine.start()
            player.play()
            isRunning = true
            diagnostics?.count(.engineStarts)
            #if DEBUG
            NSLog("HMVoice engine restarted isRunning=%@ engine=%@ playing=%@", String(isRunning), String(engine.isRunning), String(player.isPlaying))
            #endif
            onEvent?(.routeChanged)
        } catch VoiceAudioError.inputNotReady where attempt < 5 {
            configurationRetry = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                self?.handleConfigurationChange(attempt: attempt + 1)
            }
        } catch {
            isRunning = false
            onEvent?(.failed("The microphone stopped after a route change: \(error.localizedDescription)"))
        }
    }

    /// After a media services reset every engine object is invalid: build new ones and start again.
    private func handleMediaReset() {
        stop()
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        player.volume = playbackGain
        do { try start(route: route); onEvent?(.routeChanged) }
        catch { onEvent?(.failed("Audio restarted and the microphone did not come back: \(error.localizedDescription)")) }
    }

    /// The tap delivers a buffer every ~43 ms. Buffers that stop with no notification mean the input stalled:
    /// restart once, then report it.
    private func startStallWatch() {
        stallWatch?.cancel()
        stallWatch = Task { @MainActor [weak self] in
            var restarted = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled, self.isRunning else { return }
                guard InterruptionPolicy.inputStalled(lastBufferAge: self.capture.lastBufferAge) else { restarted = false; continue }
                if restarted {
                    self.isRunning = false
                    self.onEvent?(.failed("The microphone stopped delivering audio."))
                    return
                }
                restarted = true
                self.engine.stop()
                self.handleConfigurationChange(attempt: 1)
            }
        }
    }
}

enum VoiceAudioError: Error { case inputNotReady }

/// The microphone tap's side, on the audio thread: converts each buffer to 16 kHz mono and hands it on.
/// The converter is rebuilt when the hardware format changes (Zone's `converterMatching`).
final class VoiceCaptureTap: @unchecked Sendable {
    private let lock = NSLock()
    private let target: AVAudioFormat
    private var converter: AVAudioConverter?
    private var lastBuffer = ProcessInfo.processInfo.systemUptime
    var sink: (@Sendable ([Float]) -> Void)? {
        get { lock.withLock { storedSink } }
        set { lock.withLock { storedSink = newValue } }
    }
    private var storedSink: (@Sendable ([Float]) -> Void)?

    init(target: AVAudioFormat) { self.target = target }

    var lastBufferAge: TimeInterval { ProcessInfo.processInfo.systemUptime - lock.withLock { lastBuffer } }

    func reset() { lock.withLock { converter = nil; lastBuffer = ProcessInfo.processInfo.systemUptime } }

    func process(_ buffer: AVAudioPCMBuffer) {
        let (converter, sink) = lock.withLock { () -> (AVAudioConverter?, (@Sendable ([Float]) -> Void)?) in
            lastBuffer = ProcessInfo.processInfo.systemUptime
            if converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: target) }
            return (converter, storedSink)
        }
        guard let converter, let sink else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed { outStatus.pointee = .noDataNow; return nil }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, let channel = output.floatChannelData, output.frameLength > 0 else { return }
        sink(Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength))))
    }
}
#endif
