import Foundation

/// The session's clock, in milliseconds, with one-shot timers. `SystemVoiceClock` is real; tests advance a fake.
@MainActor
protocol VoiceClock: AnyObject {
    var nowMs: Int { get }
    @discardableResult
    func schedule(afterMs: Int, _ action: @escaping @MainActor () -> Void) -> VoiceTimer
}

@MainActor
protocol VoiceTimer: AnyObject { func cancel() }

@MainActor
final class SystemVoiceClock: VoiceClock {
    private let origin = ContinuousClock.now

    init() {}

    var nowMs: Int {
        let elapsed = ContinuousClock.now - origin
        return Int(elapsed.components.seconds) * 1_000 + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    func schedule(afterMs: Int, _ action: @escaping @MainActor () -> Void) -> VoiceTimer {
        let task = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(max(0, afterMs)))
            if !Task.isCancelled { action() }
        }
        return TaskVoiceTimer(task)
    }

    private final class TaskVoiceTimer: VoiceTimer {
        let task: Task<Void, Never>
        init(_ task: Task<Void, Never>) { self.task = task }
        func cancel() { task.cancel() }
    }
}

/// What voice mode needs from the open chat. `ChatModel` is the real one (VoiceChatAdapter.swift): turns go
/// through its normal send and steer paths, so spoken turns appear as normal messages.
@MainActor
protocol VoiceChat: AnyObject {
    /// The turn running in this chat, nil when none runs.
    var runningTurnID: String? { get }
    /// Sends a voice turn (`voice: {session}` on the send). False when it did not go out. `timing` is how long
    /// after his last word it went, for the bridge's latency rows; nil when the session does not know.
    func sendVoiceTurn(_ text: String, voiceSession: String, timing: VoiceSendTiming?) async -> Bool
    /// Steers the running turn with words said out loud (`spoken: true`). False when it did not go out. When the
    /// turn ends before the steer reaches it, the words go as a new voice turn on `voiceSession`, so the reply to
    /// them is spoken too (contract v1.1).
    func steerSpoken(_ text: String, voiceSession: String?) async -> Bool
    /// The existing stop for the running turn.
    func stopTurn() async
    /// Where a draft of his words would go (contract v1.4, "Drafts"): this chat's profile and its id on the Mac. Nil
    /// when the chat cannot take one now: it has no id on the Mac yet, or a turn is starting or running in it.
    var draftChat: (profile: String, session: String)? { get }
}

/// Where voice mode is, for the screens a later change adds. Captions and progress ride on the states.
enum VoiceState: Equatable, Sendable {
    case idle
    /// Downloading or loading the speech models (0...1).
    case preparing(progress: Double)
    /// The microphone is on and nothing is being said.
    case listening
    /// He is talking: the words so far.
    case hearing(partial: String)
    /// His words are going to the chat as a turn or a steer.
    case sending(text: String)
    /// A turn is running and nothing is being spoken right now.
    case waiting
    /// The phone is speaking: the sentence coming out now.
    case speaking(caption: String, utteranceID: String)
    /// A call, an alarm or Siri took the audio. Voice mode picks up after.
    case paused
    case failed(message: String)

    var isActive: Bool {
        switch self {
        case .idle, .failed: return false
        default: return true
        }
    }

    var isSpeaking: Bool {
        if case .speaking = self { return true }
        return false
    }
}

/// Why voice mode stopped on a problem, so the screens can offer the one action that helps: Settings for the
/// microphone, Try again for the models or the connection.
enum VoiceFailure: Equatable, Sendable {
    /// He said no to the microphone (Settings > Privacy & Security > Microphone).
    case microphone
    /// The bridge has no speech service right now (503 on create).
    case speechService
    /// The speech models could not download or load.
    case models
    case other
}

/// Everything the session uses, injected so tests and the simulator demo can swap any of it.
struct VoiceSessionDependencies {
    var transport: VoiceTransport
    var audio: VoiceAudio
    var recognizer: VoiceRecognizer
    var clock: VoiceClock
    var diagnostics: VoiceDiagnostics? = nil
    /// The personal vocabulary pass on final text (VoiceTextPass).
    var textPass: (String) -> String = { $0 }
    /// Whether the app is on screen, for the interruption policy.
    var appIsActive: () -> Bool = { true }
    var route: VoiceAudioRoute = .automatic
    /// Asks for the microphone (the device asks iOS once; fakes say yes).
    var requestMicrophone: () async -> Bool = { true }
    /// Runs once the session listens (the simulator demo starts its script here).
    var onStart: ((VoiceSession) -> Void)? = nil
    /// The speech service's voice and tone for this session (`caramel-2-female`, `normal`); nil leaves the
    /// service's own default.
    var voice: String? = nil
    var tone: String? = nil
    var replyPace: VoiceReplyPace = .default
    var talkMode: VoiceTalkMode = .handsFree
    var echoCancellation = true
    /// Lets the recognizer's own end-of-utterance signal end a hands-free turn before the silence hold
    /// (`VoiceEndpointTracker`). On for everyone; Debug builds turn it off with `-HMVoiceEOU 0`.
    var endOfUtteranceAssist = true
    /// The bridge lists `voice_draft_v1` (contract v1.4, "Drafts"): at a hands-free pause the session sends a draft of
    /// the words so far, so the Mac can start answering before the send. Off without the capability, and in Debug
    /// builds launched with `-HMVoiceDraft 0`; off, every request is what it was before drafts.
    var drafts = false
}

enum VoiceTalkMode: String, CaseIterable, Identifiable, Sendable {
    case handsFree, holdToTalk

    var id: String { rawValue }
    var label: String { self == .handsFree ? "Hands-free" : "Hold to talk" }
}

/// What the endpoint knew at the moment an utterance ended: when he was last heard, the hold he would have waited
/// (nil in Hold to talk, which has no timer), and whether the recognizer's end-of-utterance ended it early.
struct VoiceUtteranceEnd: Equatable, Sendable {
    var lastVoiceMs: Int?
    var holdMs: Int?
    var endedEarly = false
}

/// Sentences the bridge spoke for a turn, for captions, the echo guard and "say that again".
struct VoiceSpokenSentence: Equatable, Sendable {
    var utteranceID: String
    var turnID: String?
    var kind: String
    var text: String
}
