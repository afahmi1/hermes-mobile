import Foundation

/// Everything the voice bar shows, as plain values: the live bar reads them off the session; tests and snapshots
/// make them up. Kept out of the views so the host tests can check the words.
struct VoiceBarModel: Equatable {
    var state: VoiceState
    var micMuted = false
    var downloading = false
    var canGiveFeedback = false
    var feedbackNoted = false
    /// A line the running session left (a send that did not go out).
    var note: String?
    var botName = "Hermes"
    var silenceHold: VoiceSilenceHold?
    var talkMode: VoiceTalkMode = .handsFree
    var isHoldingToTalk = false
    var awaitingFinal = false

    init(state: VoiceState, micMuted: Bool = false, downloading: Bool = false, canGiveFeedback: Bool = false,
         feedbackNoted: Bool = false, note: String? = nil, botName: String = "Hermes", silenceHold: VoiceSilenceHold? = nil) {
        self.state = state
        self.micMuted = micMuted
        self.downloading = downloading
        self.canGiveFeedback = canGiveFeedback
        self.feedbackNoted = feedbackNoted
        self.note = note
        self.botName = botName
        self.silenceHold = silenceHold
    }

    @MainActor
    init(session: VoiceSession, voice: VoiceMode, botName: String) {
        self.init(state: session.state, micMuted: session.micMuted, downloading: voice.downloading,
                  canGiveFeedback: voice.canGiveFeedback, feedbackNoted: voice.feedbackNoted,
                  note: session.notice, botName: botName, silenceHold: session.silenceHold)
        talkMode = session.talkMode
        isHoldingToTalk = session.isHoldingToTalk
        awaitingFinal = session.awaitingFinal
    }

    var preparing: Double? {
        if case .preparing(let progress) = state { return progress }
        return nil
    }

    /// The level meter shows while the microphone is open and nothing plays.
    var listens: Bool {
        guard !micMuted, !awaitingFinal else { return false }
        if talkMode == .holdToTalk { return isHoldingToTalk }
        switch state {
        case .listening, .hearing: return true
        default: return false
        }
    }
}

/// The bar's words.
enum VoiceBarText {
    static func status(_ model: VoiceBarModel) -> String {
        if model.talkMode == .holdToTalk {
            if model.awaitingFinal { return "Sending" }
            if model.state == .listening { return "Ready" }
        }
        if model.silenceHold != nil, case .hearing = model.state { return "Sending soon" }
        return status(model.state, micMuted: model.micMuted)
    }

    static func status(_ state: VoiceState, micMuted: Bool) -> String {
        if micMuted, state.isActive, state != .paused, !isPreparing(state) { return "Mic off" }
        switch state {
        case .idle: return "Voice off"
        case .preparing: return "Getting ready"
        case .listening: return "Listening"
        case .hearing: return "Hearing you"
        case .sending: return "Sending"
        case .waiting: return "Working"
        case .speaking: return "Speaking"
        case .paused: return "Paused"
        case .failed: return "Voice stopped"
        }
    }

    /// The top row: his words, the caption, or one short line about the state.
    static func line(_ model: VoiceBarModel) -> String? {
        switch model.state {
        case .preparing(let progress):
            guard model.downloading else { return "Loading the speech model…" }
            let percent = Int((min(1, max(0, progress)) * 100).rounded(.down))
            return "Downloading the speech model: \(percent)% of \(size(VoiceModelStore.downloadEstimateBytes))"
        case .listening:
            if let note = model.note { return note }
            if model.talkMode == .holdToTalk { return "Hold the mic to talk. Release to send." }
            return model.micMuted ? "Your microphone is off. Replies still play." : "Go ahead. Say “bye” when you’re done."
        case .hearing(let partial):
            if model.isHoldingToTalk, partial.isEmpty { return "Release to send." }
            return partial.isEmpty ? "…" : partial
        case .sending(let text):
            return text
        case .waiting:
            if let note = model.note { return note }
            if model.talkMode == .holdToTalk { return "\(model.botName) is working. Hold the mic to guide it." }
            return model.micMuted ? "\(model.botName) is working. Your microphone is off."
                : "\(model.botName) is working. Talk to guide it, or say “stop the task”."
        case .speaking(let caption, _):
            return caption
        case .paused:
            return "Paused while a call or another app uses the audio. Voice mode picks up after."
        case .failed(let message):
            return message
        case .idle:
            return nil
        }
    }

    /// The line holds his words or the reply's, not a description, so it takes the main ink.
    static func isWords(_ state: VoiceState) -> Bool {
        switch state {
        case .hearing, .sending, .speaking: return true
        default: return false
        }
    }

    /// Words still arriving: cut from the front, so the newest stay in view.
    static func isPartial(_ state: VoiceState) -> Bool {
        if case .hearing = state { return true }
        return false
    }

    /// The states whose line gives way to a note the session left (a send that did not go out).
    static func showsNote(_ state: VoiceState) -> Bool {
        state == .listening || state == .waiting
    }

    static func isPreparing(_ state: VoiceState) -> Bool {
        if case .preparing = state { return true }
        return false
    }

    static var downloadQuestion: String {
        "Voice mode listens on this iPhone, so it needs a one-time download of about "
            + size(VoiceModelStore.downloadEstimateBytes)
            + ". Your voice stays on the phone; only the words go to the chat."
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
