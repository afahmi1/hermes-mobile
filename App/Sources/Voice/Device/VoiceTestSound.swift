#if os(iOS)
import AVFoundation

/// A local check of the voice playback graph. No model, chat, network or microphone samples are used, but the
/// microphone permission is needed to open exactly the same voice-processed input/output session.
@MainActor
enum VoiceTestSound {
    enum Problem: LocalizedError {
        case microphone, noPlayback, routeChanged

        var errorDescription: String? {
            switch self {
            case .microphone: "Allow microphone access in Settings to test the same audio route as voice mode."
            case .noPlayback: "The voice engine didn’t finish playing the test sound."
            case .routeChanged: "The audio route changed or was interrupted. Try the test again."
            }
        }
    }

    static func play() async throws -> String {
        guard await VoiceAudioEngine.requestMicrophone() else { throw Problem.microphone }
        try Task.checkCancellation()
        let audio = VoiceAudioEngine()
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

        // Enabling voice processing can cause an immediate I/O configuration change. Wait for the player
        // clock to advance across several polls without a restart, or that change could discard the tone.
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
        audio.beginUtterance("local-test-tone")
        audio.enqueue(pcm: tone())
        let playbackDeadline = clock.now + .seconds(3)
        while !played {
            guard !wasInterrupted, routeGeneration == generation else { throw Problem.routeChanged }
            guard clock.now < playbackDeadline else { throw Problem.noPlayback }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard !wasInterrupted, routeGeneration == generation,
              session.currentRoute.outputs.map(\.uid) == ports.map(\.uid) else { throw Problem.routeChanged }
        #if DEBUG
        NSLog("HMVoice test tone finished samples=24000 frequency=440 output=%@ volume_pct=%d",
              ports.map(\.portType.rawValue).joined(separator: ","), volume)
        #endif
        return "Played on \(route.isEmpty ? "an unknown route" : route) (\(volume)% volume)."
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
