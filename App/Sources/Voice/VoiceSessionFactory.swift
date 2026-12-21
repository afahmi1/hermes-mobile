import Foundation
#if canImport(UIKit)
import UIKit
#endif

#if DEBUG && targetEnvironment(simulator)
enum VoiceSimulatorProbe {
    static var utterance: String? {
        guard !DemoMode.isOn, let text = UserDefaults.standard.string(forKey: "HMVoiceProbeUtterance"), !text.isEmpty else { return nil }
        return text
    }
}
#endif

/// Builds voice mode for a chat. ChatScreen holds a `VoiceMode.app()` and shows the voice control only when the
/// bridge lists `voice_v1` (`BridgeCapabilities.voice`).
extension VoiceSession {
    #if os(iOS) && canImport(FluidAudio)
    /// The device's audio engine and recognizer, or, in Debug builds launched with `-HMDemo 1 -HMDemoVoice 1`,
    /// the demo's scripted recognizer and silent player against the demo bridge's canned fixture stream.
    /// UI tests add `-HMDemoVoiceSlow N` (play N times slower, so captions stay up) and `-HMDemoVoiceBarge 1`
    /// (the second line is said over the reply). `drafts`: the bridge lists `voice_draft_v1`.
    static func make(chat: VoiceChat, drafts: Bool = false) -> VoiceSession {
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
        return VoiceSession(chat: chat, dependencies: .device(drafts: drafts))
    }
    #endif
}

extension VoiceMode {
    #if os(iOS) && canImport(FluidAudio)
    /// Voice mode for a chat screen: the device session, or the demo's in Debug builds launched with
    /// `-HMDemo 1 -HMDemoVoice 1` (whose models count as installed unless `-HMDemoVoiceFirstRun 1`).
    static func app() -> VoiceMode {
        VoiceMode(make: { VoiceSession.make(chat: $0, drafts: $1) }, modelsInstalled: {
            #if DEBUG
            if DemoMode.isOn, VoiceDemoBridge.advertised { return !UserDefaults.standard.bool(forKey: "HMDemoVoiceFirstRun") }
            #if targetEnvironment(simulator)
            if VoiceSimulatorProbe.utterance != nil { return true }
            #endif
            #endif
            return VoiceModelStore.isInstalled()
        })
    }
    #endif
}

#if os(iOS) && canImport(FluidAudio)
extension VoiceSessionDependencies {
    /// The real thing: the bridge through `API.shared`, one voice-processed audio engine, FluidAudio on the CPU,
    /// Zone's vocabulary pass with the words in Application Support.
    @MainActor
    static func device(route: VoiceAudioRoute = .automatic, drafts: Bool = false) -> VoiceSessionDependencies {
        let api = API.shared
        let echoCancellation = VoiceSettings.echoCancellation
        let diagnostics = VoiceDiagnostics.device(api: api, echoCancellation: echoCancellation)
        let audio = VoiceAudioEngine(diagnostics: diagnostics, echoCancellation: echoCancellation)
        #if DEBUG && targetEnvironment(simulator)
        if let text = VoiceSimulatorProbe.utterance {
            let recognizer = ScriptedVoiceRecognizer()
            var deps = VoiceSessionDependencies(transport: api, audio: audio, recognizer: recognizer,
                                                clock: SystemVoiceClock(), diagnostics: diagnostics, route: route,
                                                echoCancellation: echoCancellation)
            deps.onStart = { session in
                Task { @MainActor [weak session] in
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
            requestMicrophone: { await VoiceAudioEngine.requestMicrophone() })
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
