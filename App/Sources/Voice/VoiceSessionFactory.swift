import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Builds voice mode for a chat. ChatScreen holds a `VoiceMode.app()` and shows the voice control only when the
/// bridge lists `voice_v1` (`BridgeCapabilities.voice`).
extension VoiceSession {
    #if os(iOS) && canImport(FluidAudio)
    /// The device's audio engine and recognizer, or, in Debug builds launched with `-HMDemo 1 -HMDemoVoice 1`,
    /// the demo's scripted recognizer and silent player against the demo bridge's canned fixture stream.
    static func make(chat: VoiceChat) -> VoiceSession {
        #if DEBUG
        if DemoMode.isOn, VoiceDemoBridge.advertised { return demo(chat: chat) }
        #endif
        return VoiceSession(chat: chat, dependencies: .device())
    }
    #endif
}

extension VoiceMode {
    #if os(iOS) && canImport(FluidAudio)
    /// Voice mode for a chat screen: the device session, or the demo's in Debug builds launched with
    /// `-HMDemo 1 -HMDemoVoice 1` (whose models count as installed unless `-HMDemoVoiceFirstRun 1`).
    static func app() -> VoiceMode {
        VoiceMode(make: { VoiceSession.make(chat: $0) }, modelsInstalled: {
            #if DEBUG
            if DemoMode.isOn, VoiceDemoBridge.advertised { return !UserDefaults.standard.bool(forKey: "HMDemoVoiceFirstRun") }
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
    static func device(route: VoiceAudioRoute = .automatic) -> VoiceSessionDependencies {
        var deps = VoiceSessionDependencies(
            transport: API.shared, audio: VoiceAudioEngine(), recognizer: FluidVoiceRecognizer(),
            clock: SystemVoiceClock(), textPass: VoiceTextPass.make(),
            appIsActive: { UIApplication.shared.applicationState == .active }, route: route,
            requestMicrophone: { await VoiceAudioEngine.requestMicrophone() })
        deps.voice = VoiceSettings.chosenVoice?.serviceName
        deps.tone = VoiceSettings.chosenTone?.rawValue
        return deps
    }
}
#endif
