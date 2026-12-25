import Foundation
import Observation

/// One chat's voice presentation and controls, owned by VoiceCenter (docs/voice/app.md, "Screens"). It asks before
/// the first model download, keeps what a finished session left to say, and tracks the reply that "say that again"
/// and "sounded wrong" act on. No SwiftUI here: the tests drive it with fakes.
@MainActor @Observable
final class VoiceMode {
    /// What a finished session leaves above the composer: one plain line and, when it helps, one action.
    struct Notice: Equatable {
        enum Action: Equatable { case openSettings, tryAgain }
        var text: String
        var action: Action?
    }

    /// The running session. The voice bar takes the composer's place while it is set.
    private(set) var session: VoiceSession?
    /// The first start on this phone: the model's size and a yes or no, before anything downloads.
    private(set) var askingToDownload = false
    /// This start fetches the models, so the bar says "Downloading" with the size rather than "Getting ready".
    private(set) var downloading = false
    /// What the last session left to say. Shown above the composer until dismissed or voice mode starts again.
    var notice: Notice?
    /// The reply sentence the feedback controls act on: set when a reply plays, cleared when his next words go out.
    private(set) var feedbackUtterance: String?
    /// Sentences he already marked "sounded wrong" in this session.
    private(set) var markedWrong: Set<String> = []
    /// Every transition of the running session, after this model's own bookkeeping.
    @ObservationIgnored var onTransition: ((VoiceState) -> Void)?
    /// The bridge lists `voice_draft_v1` (contract v1.4, "Drafts"), as VoiceCenter last read its capabilities. A session
    /// takes it when it starts.
    @ObservationIgnored var draftsListed = false
    /// Set before `begin` when Standby starts the session (docs/voice/STANDBY.md, section 8).
    @ObservationIgnored var conversation: VoiceConversation?
    /// The session is gone, however it went; also when it was ended before it could start.
    @ObservationIgnored var onFinished: ((VoiceSession) -> Void)?

    /// Makes the session for a chat; the second argument is `draftsListed` at that moment.
    @ObservationIgnored private let make: @MainActor (VoiceChat, Bool) -> VoiceSession
    @ObservationIgnored private let modelsInstalled: () -> Bool
    @ObservationIgnored private var waitingChat: VoiceChat?
    @ObservationIgnored private var starting: Task<Void, Never>?

    init(make: @escaping @MainActor (VoiceChat, Bool) -> VoiceSession, modelsInstalled: @escaping () -> Bool) {
        self.make = make
        self.modelsInstalled = modelsInstalled
    }

    var isOn: Bool { session != nil }
    var modelsReady: Bool { modelsInstalled() }
    var canGiveFeedback: Bool { feedbackUtterance != nil }
    /// The reply on offer was already marked "sounded wrong".
    var feedbackNoted: Bool { feedbackUtterance.map(markedWrong.contains) ?? false }

    /// The composer's voice control. The first time on this phone it asks before the models download.
    func begin(_ chat: VoiceChat, offerDownload: Bool = true) {
        guard session == nil, !askingToDownload else { return }
        notice = nil
        if modelsReady { return start(chat, downloading: false) }
        guard offerDownload else { return }
        waitingChat = chat
        askingToDownload = true
    }

    func agreeToDownload() {
        askingToDownload = false
        guard let chat = waitingChat else { return }
        waitingChat = nil
        start(chat, downloading: true)
    }

    func declineDownload() {
        askingToDownload = false
        waitingChat = nil
    }

    /// End, "type instead", and Cancel during the download. The chat and any running turn carry on.
    func end(why: StandbyConversationResult.Why = .user) {
        starting?.cancel()
        guard let session else { return }
        session.conversation?.why = session.conversation?.why ?? why
        if session.state.isActive || session.voiceSessionID != nil { session.end(why: why) } else { finish(session) }
    }

    func toggleMicrophone() {
        guard let session else { return }
        session.setMicMuted(!session.micMuted)
    }

    /// "Say that again": the reply on offer, re-spoken through `say`.
    func sayAgain() {
        session?.repeatLast()
    }

    /// "Sounded wrong" (`misheard`) about the reply sentence on offer.
    func soundedWrong() {
        guard let session, let utterance = feedbackUtterance, !markedWrong.contains(utterance) else { return }
        markedWrong.insert(utterance)
        session.feedback(.misheard, utteranceID: utterance)
    }

    private func start(_ chat: VoiceChat, downloading: Bool) {
        // Clips playing in the chat stop and hand the audio session back before the voice session sets it up.
        InlineAudio.shared.voiceWillStart("voice")
        let session = make(chat, draftsListed)
        if let conversation { session.conversation = conversation }
        self.downloading = downloading
        feedbackUtterance = nil
        markedWrong = []
        session.onTransition = { [weak self, weak session] state in
            guard let self, let session, self.session === session else { return }
            self.changed(state, in: session)
        }
        self.session = session
        starting = Task {
            guard !Task.isCancelled else { return }
            await session.start()
        }
    }

    private func changed(_ state: VoiceState, in session: VoiceSession) {
        switch state {
        case .idle, .failed:
            finish(session)
        case .speaking(_, let id):
            if session.lastReply.contains(where: { $0.utteranceID == id }) { feedbackUtterance = id }
        case .hearing:
            // A line about the last send stays until he talks again.
            if session.notice != nil { session.notice = nil }
        case .sending:
            feedbackUtterance = nil
        default:
            break
        }
        onTransition?(state)
    }

    private func finish(_ session: VoiceSession) {
        starting = nil
        if let text = session.notice { notice = Self.notice(text, failure: session.failure) }
        self.session = nil
        downloading = false
        feedbackUtterance = nil
        InlineAudio.shared.voiceDidEnd("voice")
        onFinished?(session)
    }

    /// The line left above the composer: short where the button says the rest.
    static func notice(_ text: String, failure: VoiceFailure?) -> Notice {
        switch failure {
        case .microphone: return Notice(text: "Voice mode needs the microphone.", action: .openSettings)
        case .speechService: return Notice(text: text + " Typing works as usual.", action: nil)
        case .models, .other: return Notice(text: text, action: .tryAgain)
        case nil: return Notice(text: text, action: nil)
        }
    }
}
