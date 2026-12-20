import Foundation

/// The desktop trusts talk-over from its uncancelled mic only after it has evidence of an echo-free route.
/// iOS has one processed input and VAD alone cannot distinguish the user from speaker bleed. Duck, never
/// mute, while tentative; cut only after both 300 ms more of voice and recognized words unlike the reply.
struct VoiceBargeGate: Equatable {
    static let confirmVoicedMs = 300
    static let confirmWindowMs = 1_500
    static let duckedGain: Float = 0.5

    enum Action: Equatable {
        case none
        case duck
        case restore
        /// Confirmed: drop unplayed audio, restore full gain, and call `barge` once.
        case barge
    }

    private(set) var duckedAtMs: Int?
    private(set) var voicedMs = 0
    /// After a barge the gate stays quiet until the next reply starts playing.
    private(set) var tripped = false

    /// One voice activity frame. `playing` is true while reply audio is coming out of the speaker.
    mutating func frame(voiced: Bool, durationMs: Int, playing: Bool, nowMs: Int) -> Action {
        if tripped { return .none }
        if !playing { return cancelCandidate() }
        if let expired = expire(nowMs: nowMs) { return expired }
        guard duckedAtMs != nil else {
            guard voiced else { return .none }
            duckedAtMs = nowMs
            return .duck
        }
        if voiced { voicedMs = min(Self.confirmVoicedMs, voicedMs + durationMs) }
        return .none
    }

    mutating func confirm(transcript: String, spoken: String, nowMs: Int) -> Action {
        if let expired = expire(nowMs: nowMs) { return expired }
        guard duckedAtMs != nil, voicedMs >= Self.confirmVoicedMs, !spoken.isEmpty,
              VoiceEchoGuard.normalize(transcript).count >= VoiceEchoGuard.minLength,
              !VoiceEchoGuard.isEcho(transcript, spoken: spoken) else { return .none }
        tripped = true
        duckedAtMs = nil
        return .barge
    }

    /// The clock moved without a frame (the session's timer): restore gain after a cough or echo.
    mutating func tick(nowMs: Int) -> Action { expire(nowMs: nowMs) ?? .none }

    /// A new reply started playing: barge-in is possible again.
    mutating func rearm() {
        tripped = false
        duckedAtMs = nil
        voicedMs = 0
    }

    @discardableResult
    mutating func cancelCandidate() -> Action {
        guard duckedAtMs != nil else { return .none }
        duckedAtMs = nil
        voicedMs = 0
        return .restore
    }

    private mutating func expire(nowMs: Int) -> Action? {
        guard let ducked = duckedAtMs, nowMs - ducked >= Self.confirmWindowMs else { return nil }
        return cancelCandidate()
    }
}
