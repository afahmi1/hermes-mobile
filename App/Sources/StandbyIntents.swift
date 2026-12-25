import AppIntents
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// "Talk to Hermes": opens Prometheus on the chat Standby talks in (`hm.standby.chat`) and turns voice mode on there, as
/// a tap on the waveform would, with its usual questions. It works with no Standby at all: "Hey Siri, talk to Hermes in
/// Prometheus" (docs/voice/STANDBY.md, section 8).
///
/// iOS lists App Shortcuts from the installed app, whatever the Mac can do. On a bridge without `voice_v1` this one opens
/// the chat and leaves it at that.
struct TalkToHermesIntent: AppIntent {
    static let title: LocalizedStringResource = "Talk to Hermes"
    static let description = IntentDescription("Open Prometheus and start talking to Hermes.")
    static let openAppWhenRun = true

    init() {}

    func perform() async throws -> some IntentResult {
        await TalkToHermes.start()
        return .result()
    }
}

@MainActor
private enum TalkToHermes {
    static func start() async {
        #if os(iOS) && canImport(FluidAudio)
        guard let app = await onScreen() else { return AgentIntentHandlers.open(AgentLinks.open) }
        let center = app.voiceCenter
        await center.refreshCapabilities()
        guard let place = await center.conversationPlace() else { return AgentIntentHandlers.open(AgentLinks.open) }
        // The link a widget would open, so the chat's tab and screen come up the same way.
        AgentIntentHandlers.open(place.session.map { AgentLinks.chat(profile: place.bot, session: $0) }
                                 ?? AgentLinks.newChat(profile: place.bot))
        guard center.available, let chat = app.inboxPath.last, chat.profile == place.bot, chat.sessionId == place.session else { return }
        center.beginFromScreen(app.chat(for: chat))
        #else
        AgentIntentHandlers.open(AgentLinks.open)
        #endif
    }

    #if os(iOS) && canImport(FluidAudio)
    /// The app, once its window is active: iOS can run an intent before that, and both the microphone question and the
    /// audio session need it. Nil when it does not come up within ten seconds.
    private static func onScreen() async -> AppModel? {
        for _ in 0..<200 {
            if let app = ReplyNotifier.shared.appRef, UIApplication.shared.applicationState == .active { return app }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }
    #endif
}
