import Foundation

/// One content-free report for the life of a voice session. Backgrounding sends a cumulative checkpoint;
/// ending sends a higher revision of the same random report ID, so the Mac keeps just one line.
@MainActor
final class VoiceDiagnostics {
    static let sharingKey = "hm.voiceDiagnostics"
    static let sharingDefault = true
    static var sharing: Bool { isSharing(in: .standard) }

    static func isSharing(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: sharingKey) == nil ? sharingDefault : defaults.bool(forKey: sharingKey)
    }

    enum Frame: String, CaseIterable {
        case pcm, sentenceStart = "sentence_start", turnEnd = "turn_end", flushed, keepalive, end, unknownEvent = "unknown_event", unknownWire = "unknown_wire"
    }
    enum Counter: String, CaseIterable {
        case streamBytes = "stream_bytes", gateBarges = "gate_barges"
        case engineStarts = "engine_starts", configurationChanges = "configuration_changes", interruptions
        case enqueueDroppedNotRunning = "enqueue_dropped_not_running", routeChanges = "route_changes"
        /// The recognizer's end-of-utterance in hands-free turns. Signals: heard while he had the turn. Sends: turns
        /// the rule ended before the silence hold. Cancelled: he spoke again before the floor after a signal.
        /// Resumed: he spoke within 2 s of a turn the rule ended, with no reply playing (a possible cut-off).
        case endOfUtteranceSignals = "eou_signals", endOfUtteranceSends = "eou_sends"
        case endOfUtteranceCancelled = "eou_cancelled", endOfUtteranceResumed = "eou_resumed"
        /// Drafts of hands-free turns (contract v1.4). Sent: POSTs. Cancelled: DELETEs of drafts the bridge may hold.
        /// Attached: sends that named their draft. Numbers only, like every counter here.
        case draftsSent = "drafts_sent", draftsCancelled = "drafts_cancelled", draftsAttached = "drafts_attached"
    }
    enum Problem: String, CaseIterable {
        case audioStart = "audio_start", audioRestart = "audio_restart"
        case recognizer, streamClosed = "stream_closed", streamHTTP = "stream_http", streamIO = "stream_io", frameParse = "frame_parse"
        case audioBuffer = "audio_buffer", barge, attach, send, steer, speechEnded = "speech_ended"
    }
    enum Port: String {
        case speaker, receiver, microphone, headphones, headsetMic = "headset_mic", bluetoothHFP = "bluetooth_hfp"
        case bluetoothA2DP = "bluetooth_a2dp", bluetoothLE = "bluetooth_le", usb, airPlay = "airplay", car, hdmi
        case lineIn = "line_in", lineOut = "line_out", other
    }

    private let send: ([String: Any]) -> Void
    private let outputVolume: () -> Int?
    private let echoCancellation: Bool
    private var id = UUID()
    private var revision = 0
    private var frames: [Frame: Int] = [:]
    private var counters: [Counter: Int] = [:]
    private var errors: [Problem: Int] = [:]
    private var receivedBytes = 0
    var scheduledFrames = 0
    var playedFrames = 0
    var rescheduledFrames = 0
    var restartsMidReply = 0
    var underruns = 0
    private var bluetoothOutput = "none"
    private var headsetMicrophoneUsed = false
    private var routes: [[String: Any]] = []

    init(echoCancellation: Bool = true, outputVolume: @escaping () -> Int? = { nil },
         send: @escaping ([String: Any]) -> Void) {
        self.echoCancellation = echoCancellation
        self.outputVolume = outputVolume
        self.send = send
    }

    func reset() {
        id = UUID()
        revision = 0
        frames = [:]
        counters = [:]
        errors = [:]
        receivedBytes = 0
        scheduledFrames = 0
        playedFrames = 0
        rescheduledFrames = 0
        restartsMidReply = 0
        underruns = 0
        bluetoothOutput = "none"
        headsetMicrophoneUsed = false
        routes = []
    }

    func count(_ counter: Counter, by n: Int = 1) { counters[counter, default: 0] += n }
    func problem(_ error: Problem) { errors[error, default: 0] += 1 }
    func frame(_ kind: Frame, by n: Int = 1) { frames[kind, default: 0] += n }
    func pcm(bytes: Int) { frame(.pcm); receivedBytes += bytes }

    func route(input: [Port], output: [Port], volume: Int, initial: Bool) {
        if !initial { count(.routeChanges) }
        bluetoothOutput = output.contains(.bluetoothHFP) ? "hfp" : output.contains(.bluetoothA2DP) ? "a2dp" : "none"
        headsetMicrophoneUsed = input.contains(.headsetMic) || input.contains(.bluetoothHFP)
        // Keep the starting route and the latest changes, even in a long-running session.
        if routes.count == 12 { routes.remove(at: 1) }
        routes.append(["at": initial ? "start" : "change", "input": input.prefix(8).map(\.rawValue),
                       "output": output.prefix(8).map(\.rawValue), "volume_pct": volume])
    }

    func flush(ended: Bool) {
        revision += 1
        let info = Bundle.main.infoDictionary
        var body: [String: Any] = ["v": 1, "id": id.uuidString, "revision": revision, "ended": ended,
                                  "version": info?["CFBundleShortVersionString"] as? String ?? "unknown",
                                  "build": info?["CFBundleVersion"] as? String ?? "unknown",
                                  "frames": Dictionary(uniqueKeysWithValues: Frame.allCases.map { ($0.rawValue, frames[$0, default: 0]) }),
                                  "errors": Dictionary(uniqueKeysWithValues: errors.map { ($0.key.rawValue, $0.value) }),
                                  "pcm_received_ms": receivedBytes / 48, "scheduled_ms": scheduledFrames / 24,
                                  "played_ms": playedFrames / 24, "routes": routes,
                                  "underruns": underruns, "rescheduled_ms": rescheduledFrames / 24,
                                  "restarts_mid_reply": restartsMidReply, "echo_cancellation": echoCancellation,
                                  "bluetooth_output": bluetoothOutput, "headset_microphone_used": headsetMicrophoneUsed]
        body["output_volume_pct"] = outputVolume()
        for counter in Counter.allCases { body[counter.rawValue] = counters[counter, default: 0] }
        send(body)
    }
}

#if os(iOS)
import UIKit
import AVFoundation

extension VoiceDiagnostics {
    static func device(api: API, echoCancellation: Bool) -> VoiceDiagnostics? {
        guard sharing, !DemoMode.isOn, api.isSignedIn else { return nil }
        return VoiceDiagnostics(echoCancellation: echoCancellation, outputVolume: { volume(AVAudioSession.sharedInstance()) }) { body in
            guard sharing else { return }
            let application = UIApplication.shared
            var allowance = UIBackgroundTaskIdentifier.invalid
            var upload: Task<Void, Never>?
            func finish() {
                if allowance != .invalid { application.endBackgroundTask(allowance); allowance = .invalid }
            }
            allowance = application.beginBackgroundTask(withName: "Voice diagnostics") { upload?.cancel(); finish() }
            upload = Task {
                defer { finish() }
                guard sharing, !Task.isCancelled else { return }
                do { _ = try await api.callJSON("/m/diagnostics/voice", method: "POST", body: body) }
                catch {
                    #if DEBUG
                    // Do not log server responses or request bodies.
                    NSLog("HMVoice diagnostics upload failed")
                    #endif
                }
            }
        }
    }

    static func volume(_ session: AVAudioSession) -> Int { Int((session.outputVolume * 100).rounded()) }

    static func port(_ port: AVAudioSession.Port) -> Port {
        switch port {
        case .builtInSpeaker: .speaker
        case .builtInReceiver: .receiver
        case .builtInMic: .microphone
        case .headphones: .headphones
        case .headsetMic: .headsetMic
        case .bluetoothHFP: .bluetoothHFP
        case .bluetoothA2DP: .bluetoothA2DP
        case .bluetoothLE: .bluetoothLE
        case .usbAudio: .usb
        case .airPlay: .airPlay
        case .carAudio: .car
        case .HDMI: .hdmi
        case .lineIn: .lineIn
        case .lineOut: .lineOut
        default: .other
        }
    }
}
#endif
