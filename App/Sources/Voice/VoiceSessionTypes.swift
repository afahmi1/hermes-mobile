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
    /// A turn here waits for his approval or an answer. Only a conversation from Standby asks: it has no screen.
    var needsPerson: Bool { get }
    /// The reply to his last message has words here by now. Only a conversation from Standby asks.
    var replyHasText: Bool { get }
    /// This chat on the Mac; nil until its first message made it there.
    var place: VoicePlace? { get }
}

extension VoiceChat {
    var needsPerson: Bool { false }
    var replyHasText: Bool { false }
    var place: VoicePlace? { nil }
}

/// A bot and one of its chats, or a new chat there when `session` is nil.
struct VoicePlace: Equatable, Sendable {
    var bot: String
    var session: String?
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

// MARK: a conversation Standby starts (docs/voice/STANDBY.md, section 8)

/// Made by the Standby center when it hears the wake phrase.
struct StandbyConversationRequest {
    /// 16 kHz mono. It starts 200 ms before the phrase ended and goes on live, with no gap.
    var audio: AsyncStream<[Float]>
    /// Play the short "I heard you" sound first, or the one for "but I can't" when nothing can start.
    var earcon: Bool
}

struct StandbyConversationResult: Equatable, Sendable {
    enum Why: String, Sendable { case silence, goodbye, noSpeech = "no_speech", error, user, interrupted, notReady = "not_ready", noAudio = "no_audio" }
    var why: Why
    /// At least one message went out.
    var sent: Bool
    /// How many of his messages went out: new turns, and words for a turn that was running.
    var turns: Int
    /// From the wake to the end.
    var seconds: Double

    /// Nothing was started and nothing was said.
    static let notReady = Self(why: .notReady, sent: false, turns: 0, seconds: 0)
}

/// When a conversation is over by itself, in milliseconds on the session's clock.
struct VoiceConversationLimits: Equatable, Sendable {
    /// What the Mac may take from the wake until the session can listen, all it is asked for together. The phone's own work,
    /// loading the speech models above all, does not count.
    var macMs = 8_000
    /// What the Mac may take to take a message of his, from the moment it is handed over. How long the turn runs does not count.
    var takeMs = 8_000
    /// He has said nothing this long after it began to listen.
    var noSpeechMs = 6_000
    /// Silence after a reply has finished.
    var silenceMs = 8_000
    /// While a turn runs: so long after his last words to it, what the microphone hears is no longer for it.
    var steerMs = 8_000
    /// Nobody has said a thing for this long while a turn runs. The turn goes on; its reply comes as a notification.
    var idleTurnMs = 300_000
    /// How long after a turn ended the Mac may still be sending its last words, if it never says that it is done.
    var lateReplyMs = 15_000
    /// How long "That needs your OK in the app." may take to come and be said.
    var closingLineMs = 10_000
    /// A recognizer that is behind and has reported nothing for this long will not catch up.
    var stuckMs = 10_000
}

/// What a session keeps while it is a conversation Standby started: where its audio comes from, what is still the wake
/// phrase, and what it needs to tell when it is over. The rules are at the end of VoiceSessionPlayback.swift.
@MainActor
final class VoiceConversation {
    let audio: VoiceHandedAudio
    /// "I heard you", which plays since the wake. Nothing is read from `audio` before it is over.
    var sound: VoiceSound?
    let limits: VoiceConversationLimits
    /// The Mac's time, of which the session's own request takes the rest. Nil: no limit.
    let mac: VoiceMacTime?
    /// Until the first thing he says is done.
    private(set) var tail: VoiceWakeTail?
    private var heard = ""
    private var heardMs = 0
    private var caughtUp = false

    var startedMs: Int?
    var turns = 0
    /// His messages that the Mac has not taken yet, in order.
    private var onItsWay: [Task<Bool, Never>] = []
    /// It did not take one in time, so this is over (`VoiceSession.notTaken`).
    private(set) var macSilent = false
    /// Why it ended; the first reason counts.
    var why: StandbyConversationResult.Why?
    var seconds = 0.0
    /// Since when nobody is talking and no reply is on its way; nil while one is.
    var quietSinceMs: Int?
    /// When the recognizer last reported on a piece of audio.
    var frameAtMs = 0
    /// Since when a turn runs with nothing heard and nothing spoken.
    var idleSinceMs: Int?
    /// Since when the turn that runs has had no words from him.
    var steerSinceMs: Int?
    /// The microphone is not listened to until the reply has been said.
    var ignoresMicrophone = false
    /// The Mac still has to say that its speech about a turn is over (`turn_end`).
    var replyDue = false
    /// When the chat had no running turn any more while that was still due.
    var turnStoppedMs: Int?
    /// The turn of his last message, as soon as the chat knows it.
    var turn: String?
    /// Turns that owe him no more sound: he has heard something of the reply, he cut it short, or it is from before.
    private(set) var settled: Set<String> = []
    /// What the sound that comes now is: "reply", or "progress" for a line about a tool that takes long.
    var pieceKind = ""
    /// Set once it only has "That needs your OK in the app." left to say.
    var closingSinceMs: Int?
    var closingHeard = false

    init(_ request: StandbyConversationRequest, phrases: [String] = [], limits: VoiceConversationLimits = .init(), mac: VoiceMacTime? = nil) {
        audio = VoiceHandedAudio(request.audio)
        self.limits = limits
        self.mac = mac
        tail = VoiceWakeTail(phrases: phrases)
    }

    /// How far the recognizer is behind the audio it was given, while it works through what he said before the session
    /// was ready. It hears that faster than he said it, so a pause in it is counted in its own time. Zero for good once
    /// it has caught up.
    var lagMs: Int { caughtUp ? 0 : max(0, audio.takenSamples / 16 - heardMs) }

    /// What the recognizer says, without the wake phrase. Nil when there is nothing of his in it.
    func own(_ event: VoiceRecognizerEvent) -> VoiceRecognizerEvent? {
        switch event {
        case .activity(let voiced, let ms):
            heardMs += ms
            if lagMs < 300 { caughtUp = true }
            guard tail != nil else { return event }
            return .activity(voiced: tail?.frame(voiced: voiced, durationMs: ms, heard: heard) == true, durationMs: ms)
        case .speechStarted:
            return tail?.began() == false ? nil : event
        case .endOfUtterance:
            return tail?.isOver == false ? nil : event
        case .partial(let text):
            heard = text
            return .partial(tail?.trim(text) ?? text)
        case .final(let text):
            defer { recognizerForgot() }
            return .final(tail?.trim(text) ?? text)
        case .failed:
            return event
        }
    }

    /// The recognizer dropped what still waited: from now on it hears him as he talks.
    func startsFromLive() {
        caughtUp = true
        recognizerForgot()
    }

    func settle(_ turn: String?) { if let turn { settled.insert(turn) } }

    /// A message of his is on its way (+1), or did not go out after all (-1).
    func sent(_ change: Int) {
        turns += change
        replyDue = change > 0
        steerSinceMs = nil
    }

    /// A message of his goes to the Mac. `send` is true once the Mac has it, and gets `takeMs` for that; then `late` runs. One
    /// message goes after the other: what he says while the first is on its way waits here, so that it can still be
    /// forgotten. Nil when they were taken back.
    func handOver(_ clock: VoiceClock, _ send: @escaping @MainActor () async -> Bool, late: @escaping @MainActor () -> Void) async -> Bool? {
        turn = nil  // it gets a new one
        let before = onItsWay.last
        let sending = Task { @MainActor () -> Bool in
            _ = await before?.value
            guard !macSilent else { return false }
            let timer = clock.schedule(afterMs: limits.takeMs, late)
            defer { timer.cancel() }
            return await send()
        }
        onItsWay.append(sending)
        let sent = await sending.value
        onItsWay.removeAll { $0 == sending }
        return macSilent ? nil : sent
    }

    /// The Mac takes none of them any more, and none of them counts as sent.
    func takeBack() {
        macSilent = true
        for sending in onItsWay {
            sending.cancel()
            sent(-1)
        }
        mac?.silent()
    }

    /// The recognizer starts from nothing again: what it had made of the phrase is gone too.
    func recognizerForgot() {
        tail = nil
        heard = ""
    }
}
