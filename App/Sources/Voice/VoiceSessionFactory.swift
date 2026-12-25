import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS) && canImport(FluidAudio)
import AVFoundation
#endif

#if DEBUG && targetEnvironment(simulator)
enum VoiceSimulatorProbe {
    static var utterance: String? {
        guard !DemoMode.isOn, let text = UserDefaults.standard.string(forKey: "HMVoiceProbeUtterance"), !text.isEmpty else { return nil }
        return text
    }

    /// `HMVoiceProbeSpeech` (JSON, in the launch environment: an argument would be read as a property list) beside
    /// `-HMVoiceProbeUtterance`: a scripted turn spoken frame by frame through the real session, transport and player
    /// (Tests/VoiceDraftProbe.py; VoiceProbeSpeaker at the end of this file).
    static var speech: VoiceProbeSpeech? {
        guard utterance != nil, let json = ProcessInfo.processInfo.environment["HMVoiceProbeSpeech"] else { return nil }
        return try? JSONDecoder().decode(VoiceProbeSpeech.self, from: Data(json.utf8))
    }
}

/// One scripted turn for Tests/VoiceDraftProbe.py. `segments`: words said over that many 256 ms voiced frames, or ""
/// for that many silent frames (a pause). `final`: what the recognizer's final reports instead of the words heard.
struct VoiceProbeSpeech: Decodable {
    struct Segment: Decodable { let words: String; let frames: Int }
    let segments: [Segment]
    let final: String?
    let startMs: Int?
    let tailMs: Int?
}
#endif

/// Builds a voice session for the app-level owner.
extension VoiceSession {
    #if os(iOS) && canImport(FluidAudio)
    /// The device's audio engine and recognizer, or, in Debug builds launched with `-HMDemo 1 -HMDemoVoice 1`,
    /// the demo's scripted recognizer and silent player against the demo bridge's canned fixture stream.
    /// UI tests add `-HMDemoVoiceSlow N` (play N times slower, so captions stay up) and `-HMDemoVoiceBarge 1`
    /// (the second line is said over the reply). `drafts`: the bridge lists `voice_draft_v1`.
    static func make(chat: VoiceChat, drafts: Bool = false, allowMicrophonePrompt: Bool = true) -> VoiceSession {
        let drafts = drafts && VoiceSettings.sendsDrafts
        #if DEBUG
        if DemoMode.isOn, VoiceDemoBridge.advertised {
            let flags = UserDefaults.standard
            let mode = VoiceSettings.talkMode
            let slowdown = max(1, flags.integer(forKey: "HMDemoVoiceSlow"))
            let lines: [VoiceDemoScript.Line]
            if mode == .holdToTalk { lines = VoiceDemoScript.holdToTalk }
            else if flags.bool(forKey: "HMDemoVoiceBarge") {
                lines = VoiceDemoScript.barge.map { line in
                    var line = line
                    if line.overReply { line.afterMs = line.afterMs * max(4, slowdown) / 4 }
                    return line
                }
            }
            else {
                switch flags.string(forKey: "HMDemoVoiceScenario") {
                case "pause": lines = VoiceDemoScript.naturalPause
                case "send-now": lines = VoiceDemoScript.sendNow
                case "eou": lines = VoiceDemoScript.endOfUtterance
                case "stop-speaking": lines = Array(VoiceDemoScript.standard.prefix(1))
                case "draft": lines = Array(VoiceDemoScript.standard.prefix(1))
                case "draft-resume": lines = VoiceDemoScript.draftResumed
                default: lines = VoiceDemoScript.standard
                }
            }
            return demo(chat: chat, lines: lines, playbackSlowdown: slowdown,
                        replyPace: VoiceSettings.replyPace, talkMode: mode,
                        endOfUtteranceAssist: VoiceSettings.endOfUtteranceAssist, drafts: drafts)
        }
        #endif
        #if DEBUG && targetEnvironment(simulator)
        if let speech = VoiceSimulatorProbe.speech { return VoiceProbeSpeaker.session(chat: chat, drafts: drafts, speech: speech) }
        #endif
        return VoiceSession(chat: chat, dependencies: .device(drafts: drafts, allowMicrophonePrompt: allowMicrophonePrompt))
    }
    #endif
}

extension VoiceCenter {
    #if os(iOS) && canImport(FluidAudio)
    static func app() -> VoiceCenter {
        let center = VoiceCenter(makeMode: { origin in
            VoiceMode(make: { VoiceSession.make(chat: $0, drafts: $1, allowMicrophonePrompt: origin == .screen) },
                      modelsInstalled: {
                #if DEBUG
                if DemoMode.isOn, VoiceDemoBridge.advertised { return !UserDefaults.standard.bool(forKey: "HMDemoVoiceFirstRun") }
                #if targetEnvironment(simulator)
                if VoiceSimulatorProbe.utterance != nil { return true }
                #endif
                #endif
                return VoiceModelStore.isInstalled()
            })
        }, readCapabilities: { try await API.shared.capabilities() }, standbyReady: { chat in
            guard API.shared.isSignedIn, AVAudioApplication.shared.recordPermission == .granted,
                  let chat = chat as? ChatModel else { return false }
            return AIConsent.shared.missing(chat.aiRecipients, sample: DemoMode.isOn).isEmpty
        }, conversations: VoiceConversationSetup(host: { ReplyNotifier.shared.appRef }))
        #if DEBUG && targetEnvironment(simulator)
        HMStandbyConversationProbe.startIfAsked(center)
        #endif
        return center
    }
    #endif
}

#if os(iOS) && canImport(FluidAudio)
extension VoiceSessionDependencies {
    /// The real thing: the bridge through `API.shared`, one voice-processed audio engine, FluidAudio on the CPU,
    /// Zone's vocabulary pass with the words in Application Support.
    @MainActor
    static func device(route: VoiceAudioRoute = .automatic, drafts: Bool = false,
                       allowMicrophonePrompt: Bool = true) -> VoiceSessionDependencies {
        let api = API.shared
        let echoCancellation = VoiceSettings.echoCancellation
        let diagnostics = VoiceDiagnostics.device(api: api, echoCancellation: echoCancellation)
        let audio = VoiceAudioEngine(diagnostics: diagnostics, echoCancellation: echoCancellation)
        #if DEBUG && targetEnvironment(simulator)
        if let text = VoiceSimulatorProbe.utterance {
            let recognizer = ScriptedVoiceRecognizer()
            let base = UserDefaults.standard.bool(forKey: "HMStandbyProbeHold") ? VoiceProbeBaseHold() : nil
            var deps = VoiceSessionDependencies(transport: api, audio: audio, recognizer: recognizer,
                                                clock: SystemVoiceClock(), diagnostics: diagnostics, route: route,
                                                requestMicrophone: { base?.start() ?? true }, echoCancellation: echoCancellation)
            deps.onStart = { session in
                Task { @MainActor [weak session] in
                    defer { base?.stop() }
                    // Let the bridge install its audio reader before submitting the turn.
                    try? await Task.sleep(for: .seconds(1))
                    guard session?.state == .listening else { return }
                    NSLog("HMVoice probe injected one recognized utterance")
                    recognizer.emit(.final(text))
                    guard UserDefaults.standard.bool(forKey: "HMVoiceProbeMixer") else { return }
                    let scenario = UserDefaults.standard.string(forKey: "HMVoiceProbeScenario")
                    for _ in 0..<50 {
                        if session?.playbackPosition != nil { break }
                        try? await Task.sleep(for: .milliseconds(40))
                    }
                    if scenario == "configuration" {
                        try? await Task.sleep(for: .milliseconds(750))
                        if session?.state.isActive == true { audio.injectPlaybackConfigurationChange() }
                    } else if scenario == "echo" {
                        NSLog("HMVoice probe injecting voiced VAD throughout playback")
                        for _ in 0..<32 {
                            guard session?.state.isActive == true else { break }
                            if session?.playbackPosition != nil { recognizer.emit(.activity(voiced: true, durationMs: 256)) }
                            try? await Task.sleep(for: .milliseconds(256))
                        }
                    }
                    if scenario != "echo" { try? await Task.sleep(for: .seconds(8)) }
                    session?.end()
                    await base?.reportAfterBorrower()
                    base?.stop()
                    NSLog("HMVoice probe complete")
                }
            }
            return deps
        }
        #endif
        var deps = VoiceSessionDependencies(
            transport: api, audio: audio, recognizer: FluidVoiceRecognizer(),
            clock: SystemVoiceClock(), diagnostics: diagnostics, textPass: VoiceTextPass.make(),
            appIsActive: { UIApplication.shared.applicationState == .active }, route: route,
            requestMicrophone: {
                if !allowMicrophonePrompt { return AVAudioApplication.shared.recordPermission == .granted }
                return await VoiceAudioEngine.requestMicrophone()
            })
        deps.voice = VoiceSettings.chosenVoice?.serviceName
        deps.tone = VoiceSettings.chosenTone?.rawValue
        deps.replyPace = VoiceSettings.replyPace
        deps.talkMode = VoiceSettings.talkMode
        deps.echoCancellation = echoCancellation
        deps.endOfUtteranceAssist = VoiceSettings.endOfUtteranceAssist
        deps.drafts = drafts
        return deps
    }
}
#endif

#if DEBUG && targetEnvironment(simulator) && os(iOS) && canImport(FluidAudio)
/// A real Standby-like hold used only by the scratch playback probe. No detector, settings or production caller.
@MainActor private final class VoiceProbeBaseHold {
    private final class Buffers: @unchecked Sendable {
        private let lock = NSLock()
        private var total = 0
        var count: Int { lock.withLock { total } }
        func received() { lock.withLock { total += 1 } }
    }

    private let engine = AVAudioEngine()
    private let buffers = Buffers()
    private let session = AVAudioSession.sharedInstance()
    private let options: AVAudioSession.CategoryOptions = [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP]
    private var activated = false
    private var installedTap = false
    private var ownsHold = false

    func start() -> Bool {
        guard UIApplication.shared.applicationState == .active, !InlineAudio.shared.hasBaseHold,
              AVAudioApplication.shared.recordPermission == .granted else { return false }
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: options)
            try session.setActive(true)
            activated = true
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw VoiceAudioError.inputNotReady }
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { [buffers] _, _ in buffers.received() }
            installedTap = true
            try engine.start()
            InlineAudio.shared.beginBaseHold()
            ownsHold = true
            NSLog("HMStandby probe base started options=%lu", session.categoryOptions.rawValue)
            return true
        } catch {
            stop()
            NSLog("HMStandby probe base failed: %@", error.localizedDescription)
            return false
        }
    }

    func reportAfterBorrower() async {
        let before = buffers.count
        try? await Task.sleep(for: .milliseconds(750))
        let sameRecipe = session.category == .playAndRecord && session.mode == .default && session.categoryOptions == options
        NSLog("HMStandby probe after stop buffersBefore=%d buffersAfter=%d recipePreserved=%@ engineRunning=%@",
              before, buffers.count, String(sameRecipe), String(engine.isRunning))
    }

    func stop() {
        guard activated else { return }
        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
        engine.stop()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        activated = false
        if ownsHold { InlineAudio.shared.endBaseHold(); ownsHold = false }
    }
}

/// Speaks a `VoiceProbeSpeech` into the real session the way the device recognizer reports speech: one VAD frame
/// per 256 ms, partials while words come, the model's end-of-utterance after the first silent frame (once per
/// utterance, as FluidAudio), the final on the session's request. Session, API transport, chat and audio engine are
/// the real ones; the transport and chat are wrapped only to log. Every step is a `HMVoiceProbe {json}` line, epoch ms.
@MainActor
final class VoiceProbeSpeaker {
    private let speech: VoiceProbeSpeech
    private let recognizer: ScriptedVoiceRecognizer
    private let chat: ProbeVoiceChat
    private var voicedIn: Int?
    private var signalledIn: Int?
    private var utterance: Int { recognizer.finishes + recognizer.resets }

    init(speech: VoiceProbeSpeech, recognizer: ScriptedVoiceRecognizer, chat: ProbeVoiceChat) {
        (self.speech, self.recognizer, self.chat) = (speech, recognizer, chat)
    }

    nonisolated static func log(_ event: String, _ fields: [String: Any] = [:]) {
        var line = fields
        (line["e"], line["t"]) = (event, (Date().timeIntervalSince1970 * 1000).rounded())
        let data = (try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])) ?? Data()
        NSLog("HMVoiceProbe %@", String(decoding: data, as: UTF8.self))
    }

    static func session(chat: VoiceChat, drafts: Bool, speech: VoiceProbeSpeech) -> VoiceSession {
        let api = API.shared, echo = VoiceSettings.echoCancellation
        let diagnostics = VoiceDiagnostics.device(api: api, echoCancellation: echo)
        let recognizer = ScriptedVoiceRecognizer(), probeChat = ProbeVoiceChat(chat)
        var deps = VoiceSessionDependencies(
            transport: ProbeVoiceTransport(api), audio: VoiceAudioEngine(diagnostics: diagnostics, echoCancellation: echo),
            recognizer: recognizer, clock: SystemVoiceClock(), diagnostics: diagnostics, textPass: VoiceTextPass.make(vocabulary: nil))
        (deps.replyPace, deps.talkMode, deps.echoCancellation) = (VoiceSettings.replyPace, VoiceSettings.talkMode, echo)
        (deps.endOfUtteranceAssist, deps.drafts) = (VoiceSettings.endOfUtteranceAssist, drafts)
        let speaker = VoiceProbeSpeaker(speech: speech, recognizer: recognizer, chat: probeChat)
        deps.onStart = { session in Task { @MainActor in await speaker.run(session) } }
        log("session", ["drafts": drafts, "talk_mode": deps.talkMode.rawValue, "pace": deps.replyPace.rawValue,
                        "eou_assist": deps.endOfUtteranceAssist])
        return VoiceSession(chat: probeChat, dependencies: deps)
    }

    func run(_ session: VoiceSession) async {
        let previous = session.onTransition
        var last = ""
        session.onTransition = { state in
            let now = String(describing: state)
            if now != last { Self.log("state", ["s": now]) }
            last = now
            previous?(state)
        }
        try? await Task.sleep(for: .milliseconds(speech.startMs ?? 1_000))
        let hold = session.talkMode == .holdToTalk
        if hold { session.beginTalkHold() }
        var said: [Substring] = []
        for segment in speech.segments {
            let words = segment.words.split(separator: " "), frames = max(1, segment.frames)
            for frame in 1...frames {
                if words.isEmpty { silent() } else {
                    if voicedIn != utterance { recognizer.emit(.speechStarted) }
                    voicedIn = utterance
                    recognizer.emit(.activity(voiced: true, durationMs: 256))
                    let text = (said + words.prefix(words.count * frame / frames)).joined(separator: " ")
                    Self.log("voiced", ["partial": text])
                    recognizer.willHear(text)
                    recognizer.emit(.partial(text))
                }
                try? await Task.sleep(for: .milliseconds(256))
            }
            said += words
        }
        if let final = speech.final { recognizer.willHear(final) }
        if hold { session.releaseTalkHold() }
        // Silence frame by frame until the reply has played and the chat is idle for 1.5 s, or the tail runs out.
        let deadline = Date().addingTimeInterval(Double(speech.tailMs ?? 12_000) / 1000)
        var idle = 0
        while Date() < deadline, session.state.isActive, idle < 6 {
            silent()
            try? await Task.sleep(for: .milliseconds(256))
            let done = chat.sends > 0 && session.state == .listening && chat.runningTurnID == nil && session.playbackPosition == nil
            idle = done ? idle + 1 : 0
        }
        Self.log("items", ["phase": "live", "items": chat.items()])
        await chat.reload()
        Self.log("items", ["phase": "reloaded", "items": chat.items()])
        session.end()
        try? await Task.sleep(for: .milliseconds(1_500))  // the session's diagnostics report reaches the bridge
        NSLog("HMVoice probe complete")
    }

    private func silent() {
        recognizer.emit(.activity(voiced: false, durationMs: 256))
        guard voicedIn == utterance, signalledIn != utterance else { return }
        signalledIn = utterance
        recognizer.emit(.endOfUtterance)
        Self.log("eou")
    }
}

/// The real chat, with each voice send logged (its words and the draft it names).
@MainActor
final class ProbeVoiceChat: VoiceChat {
    let base: VoiceChat
    private(set) var sends = 0
    init(_ base: VoiceChat) { self.base = base }
    var runningTurnID: String? { base.runningTurnID }
    var draftChat: (profile: String, session: String)? { base.draftChat }
    func steerSpoken(_ text: String, voiceSession: String?) async -> Bool {
        VoiceProbeSpeaker.log("steer", ["text": text])
        return await base.steerSpoken(text, voiceSession: voiceSession)
    }
    func stopTurn() async { await base.stopTurn() }
    func sendVoiceTurn(_ text: String, voiceSession: String, timing: VoiceSendTiming?) async -> Bool {
        sends += 1
        VoiceProbeSpeaker.log("send", ["text": text, "draft": timing?.draft ?? "", "speech_end_to_send_ms": timing?.speechEndToSendMs ?? -1,
                                       "hold_ms": timing?.holdMs ?? -1])
        let sent = await base.sendVoiceTurn(text, voiceSession: voiceSession, timing: timing)
        VoiceProbeSpeaker.log("sent", ["ok": sent])
        return sent
    }
    func items() -> [[String: String]] { (base as? ChatModel)?.items.map { ["kind": "\($0.kind)", "text": $0.text] } ?? [] }
    func reload() async { await (base as? ChatModel)?.load(quiet: true, resumeLive: false) }
}

/// The real API transport, with each draft call logged.
final class ProbeVoiceTransport: VoiceTransport, @unchecked Sendable {
    let base: VoiceTransport
    init(_ base: VoiceTransport) { self.base = base }
    func createVoiceSession(voice: String?, tone: String?) async throws -> VoiceSessionInfo {
        try await base.createVoiceSession(voice: voice, tone: tone)
    }
    func voiceAudio(session: String) -> AsyncThrowingStream<Data, Error> { base.voiceAudio(session: session) }
    func attachVoice(session: String, turnID: String) async throws { try await base.attachVoice(session: session, turnID: turnID) }
    func bargeVoice(session: String, utteranceID: String?, heardMs: Int?) async throws {
        try await base.bargeVoice(session: session, utteranceID: utteranceID, heardMs: heardMs)
    }
    func sayVoice(session: String, text: String, kind: VoiceSayKind) async throws {
        try await base.sayVoice(session: session, text: text, kind: kind)
    }
    func voiceFeedback(session: String, signal: VoiceFeedbackSignal, utteranceID: String?, note: String?) async throws {
        try await base.voiceFeedback(session: session, signal: signal, utteranceID: utteranceID, note: note)
    }
    func deleteVoiceSession(session: String) async throws { try await base.deleteVoiceSession(session: session) }
    func openVoiceDraft(session: String, draft: VoiceDraft) async throws {
        VoiceProbeSpeaker.log("draft_post", ["draft": draft.id, "text": draft.text])
        do {
            try await base.openVoiceDraft(session: session, draft: draft)
            VoiceProbeSpeaker.log("draft_posted", ["draft": draft.id])
        } catch {
            VoiceProbeSpeaker.log("draft_refused", ["draft": draft.id, "error": String(describing: error)])
            throw error
        }
    }
    func cancelVoiceDraft(session: String, draftID: String) async throws {
        VoiceProbeSpeaker.log("draft_delete", ["draft": draftID])
        try await base.cancelVoiceDraft(session: session, draftID: draftID)
    }
}
#endif

#if DEBUG && targetEnvironment(simulator) && os(iOS) && canImport(FluidAudio)
/// `-HMStandbyConversation 1`, with `HMStandbyConversationWav=<path of a 16 kHz mono WAV>` in the launch environment: one
/// conversation at launch, as Standby starts it, with that file as the microphone at the pace it was recorded and silence
/// after it. The audio session is held as Standby holds it. The Mac is whatever `HMServer` names, for the voice probes
/// Tests/voice_draft_bridge.py. All the rest is the real thing: chat, session, recognizer, player.
/// One line says how it went: `HMStandby conversation {json}`.
@MainActor
enum HMStandbyConversationProbe {
    private struct Failure: LocalizedError { let errorDescription: String? }

    static func startIfAsked(_ center: VoiceCenter) {
        guard UserDefaults.standard.bool(forKey: "HMStandbyConversation") else { return }
        Task { @MainActor in
            for _ in 0..<400 where UIApplication.shared.applicationState != .active || ReplyNotifier.shared.appRef == nil {
                try? await Task.sleep(for: .milliseconds(50))
            }
            var line: [String: Any]
            do {
                let samples = try wav(ProcessInfo.processInfo.environment["HMStandbyConversationWav"] ?? "")
                let audio = AVAudioSession.sharedInstance()
                try audio.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
                try audio.setActive(true)
                InlineAudio.shared.beginBaseHold()
                let result = await center.runStandbyConversation(StandbyConversationRequest(audio: live(samples), earcon: true))
                line = ["why": result.why.rawValue, "sent": result.sent, "turns": result.turns, "seconds": result.seconds,
                        "session_kept": audio.category == .playAndRecord && audio.mode == .default && audio.categoryOptions.contains(.mixWithOthers)]
                try? audio.setActive(false, options: .notifyOthersOnDeactivation)
                InlineAudio.shared.endBaseHold()
            } catch {
                line = ["failed": error.localizedDescription]
            }
            let json = (try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])) ?? Data()
            NSLog("HMStandby conversation %@", String(decoding: json, as: UTF8.self))
        }
    }

    private static func wav(_ path: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.fileFormat.sampleRate == 16_000, file.fileFormat.channelCount == 1, file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else { throw Failure(errorDescription: "HMStandbyConversationWav is not a 16 kHz mono file") }
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    /// 100 ms blocks on the clock, not on a sleep that drifts. It goes on until nobody listens any more.
    private static func live(_ samples: [Float]) -> AsyncStream<[Float]> {
        AsyncStream(bufferingPolicy: .unbounded) { out in
            let feed = Task.detached {
                let start = ContinuousClock.now
                for block in 0... {
                    let at = block * 1_600
                    let part = at < samples.count ? Array(samples[at..<min(at + 1_600, samples.count)]) : []
                    out.yield(part + [Float](repeating: 0, count: 1_600 - part.count))
                    do { try await ContinuousClock().sleep(until: start + .milliseconds(100 * (block + 1))) } catch { return }
                }
            }
            out.onTermination = { _ in feed.cancel() }
        }
    }
}
#endif
