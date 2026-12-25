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
    /// False for a conversation from Standby (docs/voice/STANDBY.md, section 8): Standby's own engine listens and this
    /// one only plays. No tap, no session call, no watch for a stalled input, and the input node is never touched:
    /// just reading it would give this engine an input of its own.
    var capturesMicrophone = true
    var onEvent: ((VoiceAudioEvent) -> Void)?
    var onPlayback: ((VoicePlaybackPosition?) -> Void)?
    private(set) var isRunning = false

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let capture = VoiceCaptureTap(target: VoiceAudioEngine.captureFormat)
    private var decoder = VoicePCMDecoder()
    private var route: VoiceAudioRoute = .automatic
    private var tapInstalled = false
    private var observers: [NSObjectProtocol] = []
    private var stallWatch: Task<Void, Never>?
    private var configurationRetry: Task<Void, Never>?
    private let diagnostics: VoiceDiagnostics?
    private let useHeadsetMicrophone: Bool
    private let echoCancellation: Bool
    /// A borrower never deactivates, even if the base owner has already torn its hold down.
    private var borrowed = false
    private var borrowingSession: Bool { borrowed || !capturesMicrophone || InlineAudio.shared.hasBaseHold }
    var allowsEchoCancellation: Bool { !borrowingSession }
    private var utteranceID = ""
    private var utteranceOffset = 0
    private var pieces: [VoiceScheduledPCM] = []
    private var retained: [VoiceQueuedPCM] = []
    private var waiting: [VoiceQueuedPCM] = []
    private var prefilling: [VoiceQueuedPCM] = []
    private var prefill = VoiceUtterancePrefill()
    private var drainedUtterance: String?
    private var recoveringReply = false
    /// AVAudioPlayerNode also calls completions for discarded buffers. Invalidate before stopping it.
    private var epoch = 0
    private var checkpointFrame = 0
    private var checkpointTask: Task<Void, Never>?
    private var lastReported: VoicePlaybackPosition?
    #if DEBUG && targetEnvironment(simulator)
    private var mixerRecorder: VoiceMixerRecorder?
    private var probeTapInstalled = false
    #endif

    init(diagnostics: VoiceDiagnostics? = nil, useHeadsetMicrophone: Bool = VoiceSettings.useHeadsetMicrophone,
         echoCancellation: Bool = VoiceSettings.echoCancellation) {
        self.diagnostics = diagnostics
        self.useHeadsetMicrophone = useHeadsetMicrophone
        self.echoCancellation = echoCancellation
    }

    /// Asks for the microphone once; false when he said no before (Settings > Privacy > Microphone).
    static func requestMicrophone() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func start(route: VoiceAudioRoute) throws {
        guard !isRunning || !engine.isRunning else { return }
        self.route = route
        borrowed = borrowingSession
        let plan = sessionPlan
        let audioSession = AVAudioSession.sharedInstance()
        try VoiceAudioSessionPlan.apply(plan.start, to: audioSession)
        let initial = observers.isEmpty
        if !engine.attachedNodes.contains(player) {
            engine.attach(player)
            // Voice processing links input and output: the canceller's reference is what this engine plays.
            if plan.enableVoiceProcessing { try engine.inputNode.setVoiceProcessingEnabled(true) }
            try VoiceAudioSessionPlan.apply(plan.afterGraphSetup(modeIsDefault: audioSession.mode == .default,
                hasHFP: audioSession.categoryOptions.contains(.allowBluetoothHFP)), to: audioSession)
        }
        recordRoute(initial: initial)
        if !engine.isRunning { try startGraph() }
        else { isRunning = true; scheduleWaiting() }
        #if DEBUG
        NSLog("HMVoice engine started isRunning=%@ engine=%@ output=%@ input=%@ volume=%.2f mode=%@ a2dp=%@ hfp=%@ processing=%@ tap=%@", String(isRunning),
              String(engine.isRunning), audioSession.currentRoute.outputs.map(\.portType.rawValue).joined(separator: ","),
              audioSession.currentRoute.inputs.map(\.portType.rawValue).joined(separator: ","), audioSession.outputVolume,
              audioSession.mode.rawValue, String(audioSession.categoryOptions.contains(.allowBluetoothA2DP)),
              String(audioSession.categoryOptions.contains(.allowBluetoothHFP)),
              String(plan.installsTap && engine.inputNode.isVoiceProcessingEnabled), String(tapInstalled))
        #endif
        if observers.isEmpty { observe() }
        if plan.installsTap { startStallWatch() }
    }

    func stop() {
        clearPlayback()
        stopGraph()
        #if DEBUG && targetEnvironment(simulator)
        mixerRecorder?.close()
        mixerRecorder = nil
        #endif
        try? VoiceAudioSessionPlan.apply(sessionPlan.stop, to: .sharedInstance())
    }

    private func stopGraph() {
        stallWatch?.cancel()
        configurationRetry?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        #if DEBUG && targetEnvironment(simulator)
        removeProbeTap()
        #endif
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        engine.stop()
        isRunning = false
    }

    func beginUtterance(_ id: String) {
        finishUtterance()
        utteranceID = id
        utteranceOffset = 0
        prefill = VoiceUtterancePrefill()
        decoder.reset()
    }

    func enqueue(pcm: Data) {
        let samples = decoder.decode(pcm)
        guard !samples.isEmpty else { return }
        let chunk = VoiceQueuedPCM(utteranceID: utteranceID, offset: utteranceOffset, samples: samples[...])
        utteranceOffset += samples.count
        if prefill.ready {
            waiting.append(chunk)
        } else {
            prefilling.append(chunk)
            prefill.receive(samples.count)
            if prefill.ready { releasePrefill() }
        }
        scheduleWaiting()
    }

    func finishUtterance() {
        prefill.finish()
        releasePrefill()
        scheduleWaiting()
    }

    private func releasePrefill() {
        waiting.append(contentsOf: prefilling)
        prefilling.removeAll(keepingCapacity: true)
    }

    private func startGraph() throws {
        connectPlayback()
        if sessionPlan.installsTap { try installTap() }
        engine.prepare()
        try engine.start()
        isRunning = true
        diagnostics?.count(.engineStarts)
        if recoveringReply { diagnostics?.restartsMidReply += 1; recoveringReply = false }
        scheduleWaiting()
    }

    private func scheduleWaiting() {
        guard isRunning, engine.isRunning else { return }
        for pcm in retained {
            if schedule(pcm) { diagnostics?.rescheduledFrames += pcm.samples.count }
        }
        retained.removeAll(keepingCapacity: true)
        for pcm in waiting {
            // Count only proven mid-utterance gaps. A queue can drain right at a normal sentence end, before the
            // bridge sends the next delimiter. The next chunk of the same utterance distinguishes those cases.
            if drainedUtterance == pcm.utteranceID ||
                (pieces.last.map { last in last.pcm.utteranceID == pcm.utteranceID && (nowFrame ?? 0) > last.end } ?? false) {
                diagnostics?.underruns += 1
                #if DEBUG
                NSLog("HMVoice playback underrun before source_frame=%d", pcm.offset)
                #endif
            }
            drainedUtterance = nil
            schedule(pcm)
        }
        waiting.removeAll(keepingCapacity: true)
        guard let first = pieces.first, !player.isPlaying else { return }
        player.play()
        report(first.pcm.position(after: 0))
        checkpointTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                guard let self, self.isRunning, self.engine.isRunning else { return }
                self.checkpoint()
            }
        }
    }

    @discardableResult private func schedule(_ pcm: VoiceQueuedPCM) -> Bool {
        let frameCount = pcm.samples.count
        guard let buffer = AVAudioPCMBuffer(pcmFormat: Self.playbackFormat, frameCapacity: AVAudioFrameCount(frameCount)),
              let channel = buffer.floatChannelData else { diagnostics?.problem(.audioBuffer); return false }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        pcm.samples.withUnsafeBufferPointer { channel[0].update(from: $0.baseAddress!, count: frameCount) }
        let piece = VoiceScheduledPCM(pcm: pcm, start: max(pieces.last?.end ?? 0, nowFrame ?? 0))
        pieces.append(piece)
        let token = epoch
        let end = piece.end
        diagnostics?.scheduledFrames += frameCount
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.playedBack(token, through: end) } }
        }
        #if DEBUG
        NSLog("HMVoice buffer scheduled samples=%d frame=%d", frameCount, piece.start)
        #endif
        return true
    }

    private func playedBack(_ token: Int, through frame: Int) {
        guard token == epoch, isRunning, engine.isRunning else { return }
        let completed = pieces.prefix { $0.end <= frame }
        let frames = completed.reduce(0) { $0 + $1.pcm.samples.count }
        guard let last = completed.last else { return }
        pieces.removeFirst(completed.count)
        diagnostics?.playedFrames += frames
        #if DEBUG
        NSLog("HMVoice played-back callback samples=%d", frames)
        #endif
        if pieces.isEmpty {
            drainedUtterance = last.pcm.utteranceID
            resetPlayer()
        }
        report(pieces.first?.pcm.position(after: 0))
    }

    private func report(_ position: VoicePlaybackPosition?) {
        guard position?.utteranceID != lastReported?.utteranceID else { return }
        lastReported = position
        onPlayback?(position)
    }

    private func resetPlayer() {
        epoch += 1
        checkpointTask?.cancel()
        checkpointFrame = 0
        player.stop()
    }

    private func clearPlayback() {
        resetPlayer()
        pieces.removeAll()
        waiting.removeAll()
        retained.removeAll()
        prefilling.removeAll()
        prefill = VoiceUtterancePrefill()
        drainedUtterance = nil
        recoveringReply = false
        lastReported = nil
        utteranceID = ""
        utteranceOffset = 0
        decoder.reset()
    }

    func dropQueued() { clearPlayback() }

    private func checkpoint() {
        if let nowFrame, let end = pieces.last?.end { checkpointFrame = min(end, max(checkpointFrame, nowFrame)) }
    }

    private func preservePlayback() {
        guard !pieces.isEmpty else { return }
        checkpoint()
        let rendered = pieces.reduce(0) { $0 + $1.rendered(at: checkpointFrame) }
        diagnostics?.playedFrames += rendered
        retained = pieces.compactMap { $0.remainder(at: checkpointFrame) } + retained
        recoveringReply = true
        #if DEBUG
        NSLog("HMVoice playback checkpoint frame=%d remaining_frames=%d", checkpointFrame,
              retained.reduce(0) { $0 + $1.samples.count })
        #endif
        pieces.removeAll()
        resetPlayer()
        if retained.isEmpty { report(nil) }
    }

    var hasQueuedAudio: Bool { !pieces.isEmpty || !retained.isEmpty || !waiting.isEmpty || !prefilling.isEmpty }

    var position: VoicePlaybackPosition? {
        guard let now = nowFrame, let piece = pieces.first(where: { now < $0.end }) else { return nil }
        return piece.pcm.position(after: piece.rendered(at: now))
    }

    /// The local output check waits for the live graph, not just for `start()` to return.
    var renderFrame: Int? { engine.isRunning ? engine.outputNode.lastRenderTime.map { Int($0.sampleTime) } : nil }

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
        if let echo = HMStandbyEcho.shared {
            mixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in echo.played(buffer) }
            probeTapInstalled = true
            return
        }
        guard VoiceSimulatorProbe.utterance != nil,
              UserDefaults.standard.bool(forKey: "HMVoiceProbeMixer") else { return }
        let format = mixer.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        let recorder = mixerRecorder ?? VoiceMixerRecorder()
        mixerRecorder = recorder
        mixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in recorder.record(buffer) }
        probeTapInstalled = true
    }

    private func removeProbeTap() {
        guard probeTapInstalled else { return }
        engine.mainMixerNode.removeTap(onBus: 0)
        probeTapInstalled = false
    }

    func injectPlaybackConfigurationChange() {
        guard engine.isRunning else { return }
        NSLog("HMVoice probe injecting a stopped-engine configuration change")
        checkpoint()
        engine.pause()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }
    #endif

    private var sessionPlan: VoiceAudioSessionPlan {
        VoiceAudioSessionPlan(borrowed: borrowingSession, echoCancellation: echoCancellation,
                              headsetMicrophone: useHeadsetMicrophone, route: route, handedIn: !capturesMicrophone)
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
            preservePlayback()
            isRunning = false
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
        preservePlayback()
        do {
            try startGraph()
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
        let wasRunning = isRunning
        preservePlayback()
        stopGraph()
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        if !wasRunning { observe(); return }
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
                self.checkpoint()
                self.engine.stop()
                self.handleConfigurationChange(attempt: 1)
            }
        }
    }
}

extension VoiceAudioSessionPlan {
    @MainActor static func apply(_ calls: [Call], to session: AVAudioSession) throws {
        for call in calls {
            switch call {
            case .setPlayAndRecord(let mode, let options):
                let avMode: AVAudioSession.Mode = switch mode {
                case .standard: .default
                case .voiceChat: .voiceChat
                case .spokenAudio: .spokenAudio
                }
                var avOptions: AVAudioSession.CategoryOptions = []
                if options.contains(.defaultToSpeaker) { avOptions.insert(.defaultToSpeaker) }
                if options.contains(.allowBluetoothA2DP) { avOptions.insert(.allowBluetoothA2DP) }
                if options.contains(.allowBluetoothHFP) { avOptions.insert(.allowBluetoothHFP) }
                try session.setCategory(.playAndRecord, mode: avMode, options: avOptions)
            case .setPreferredIOBufferDuration(let seconds):
                try? session.setPreferredIOBufferDuration(seconds)
            case .activate:
                try session.setActive(true)
            case .overrideOutput(let route):
                try session.overrideOutputAudioPort(route == .speaker ? .speaker : .none)
            case .setPreferredInput(let input):
                let builtIn = session.availableInputs?.first { $0.portType == .builtInMic }
                try session.setPreferredInput(input == .builtIn ? builtIn : nil)
            case .deactivateNotifyingOthers:
                try session.setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
/// The stopped mixer can advertise a different rate than it actually renders. Use the first tap buffer to
/// write the header (notably, the simulator's unprocessed audio can go from 44.1 kHz to 48 kHz at start).
private final class VoiceMixerRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var closed = false

    func record(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard !closed else { return }
            do {
                let format = buffer.format
                if file == nil {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice-mixer-probe.wav")
                    var settings = format.settings
                    settings[AVLinearPCMBitDepthKey] = 16
                    settings[AVLinearPCMIsFloatKey] = false
                    settings[AVLinearPCMIsNonInterleaved] = false
                    file = try AVAudioFile(forWriting: url, settings: settings,
                                           commonFormat: format.commonFormat, interleaved: format.isInterleaved)
                }
                guard let file, file.processingFormat.sampleRate == format.sampleRate else {
                    NSLog("HMVoice probe mixer rate changed; WAV capture incomplete")
                    closed = true
                    return
                }
                try file.write(from: buffer)
            } catch {
                NSLog("HMVoice probe mixer failed: %@", error.localizedDescription)
                closed = true
            }
        }
    }

    func close() { lock.withLock { closed = true; file = nil } }
}
#endif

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
