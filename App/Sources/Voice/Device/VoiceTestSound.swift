#if os(iOS)
import AVFoundation

/// Local checks of the live voice playback graph. No model, chat, network or microphone samples are used, but
/// microphone permission is needed to open the same input/output session as a reply.
@MainActor
enum VoiceTestSound {
    enum Sample: String, CaseIterable {
        case tone, voice

        var title: String { self == .tone ? "Play test sound" : "Play test voice" }
        var symbol: String { self == .tone ? "speaker.wave.2" : "waveform" }
        var identifier: String { self == .tone ? "settings.voiceTestSound" : "settings.voiceTestVoice" }
    }

    enum Problem: LocalizedError {
        case microphone, noPlayback, routeChanged, missingClip

        var errorDescription: String? {
            switch self {
            case .microphone: "Allow microphone access in Settings to test the same audio route as voice mode."
            case .noPlayback: "The voice engine didn’t finish playing the test sound."
            case .routeChanged: "The audio route changed or was interrupted. Try the test again."
            case .missingClip: "The bundled test voice is missing or unreadable."
            }
        }
    }

    static func play(_ sample: Sample) async throws -> String {
        let pcm: Data
        switch sample {
        case .tone: pcm = tone()
        case .voice:
            guard let url = Bundle.main.url(forResource: "VoiceTest", withExtension: "pcm"),
                  let data = try? Data(contentsOf: url), (144_000...192_000).contains(data.count), data.count.isMultiple(of: 2)
            else { throw Problem.missingClip }
            pcm = data
        }
        guard await VoiceAudioEngine.requestMicrophone() else { throw Problem.microphone }
        try Task.checkCancellation()
        // This graph follows the same base-hold policy as voice mode.
        let requestedEchoCancellation = VoiceSettings.echoCancellation
        let audio = VoiceAudioEngine(echoCancellation: requestedEchoCancellation)
        defer { audio.stop() }
        var routeGeneration = 0
        var wasInterrupted = false
        var played = false
        audio.onEvent = { event in
            switch event {
            case .routeChanged: routeGeneration += 1
            case .interruptionBegan, .failed: wasInterrupted = true
            case .interruptionEnded: break
            }
        }
        audio.onPlayback = { if $0 == nil { played = true } }
        try audio.start(route: .automatic)
        let echoCancellation = requestedEchoCancellation && audio.allowsEchoCancellation

        // Enabling voice processing can cause an immediate I/O configuration change. Wait for a stable graph
        // before taking the route snapshot, so the A/B test compares the intended output.
        let clock = ContinuousClock()
        let startDeadline = clock.now + .seconds(3)
        var previous: Int?
        var generation = routeGeneration
        var advances = 0
        while advances < 3 {
            guard !wasInterrupted else { throw Problem.routeChanged }
            guard clock.now < startDeadline else { throw Problem.noPlayback }
            try await Task.sleep(for: .milliseconds(50))
            let frame = audio.renderFrame
            if let frame, let previous, frame > previous, generation == routeGeneration {
                advances += 1
            } else {
                advances = 0
            }
            generation = routeGeneration
            previous = frame
        }

        let session = AVAudioSession.sharedInstance()
        let ports = session.currentRoute.outputs
        let volume = VoiceDiagnostics.volume(session)
        let route = ports.map(\.portName).joined(separator: ", ")
        audio.beginUtterance("local-test")
        audio.enqueue(pcm: pcm)
        audio.finishUtterance()
        let playbackDeadline = clock.now + .seconds(6)
        while !played {
            guard !wasInterrupted, routeGeneration == generation else { throw Problem.routeChanged }
            guard clock.now < playbackDeadline else { throw Problem.noPlayback }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard !wasInterrupted, routeGeneration == generation,
              session.currentRoute.outputs.map(\.uid) == ports.map(\.uid) else { throw Problem.routeChanged }
        #if DEBUG
        NSLog("HMVoice local test %@ finished samples=%d output=%@ volume_pct=%d echo_cancellation=%@",
              sample.rawValue, pcm.count / 2, ports.map(\.portType.rawValue).joined(separator: ","), volume, String(echoCancellation))
        #endif
        return "Played on \(route.isEmpty ? "an unknown route" : route) (\(volume)% volume). Echo cancellation \(echoCancellation ? "on" : "off")."
    }

    /// Exactly one second of 440 Hz in the bridge's format. The short fade removes clicks without changing length.
    private static func tone() -> Data {
        let rate = 24_000
        let fade = rate / 100
        let samples = (0..<rate).map { frame -> Int16 in
            let envelope = Double(min(fade, frame, rate - 1 - frame)) / Double(fade)
            let phase = 2 * Double.pi * 440 * Double(frame) / Double(rate)
            return Int16((sin(phase) * envelope * 8_000).rounded()).littleEndian
        }
        return samples.withUnsafeBytes { Data($0) }
    }
}
#endif
