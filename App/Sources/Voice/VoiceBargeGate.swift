import Foundation

/// Barge-in while the phone speaks (docs/voice/CONTRACT.md "Phone behavior"): speech detected during
/// playback mutes it at once; once confirmed as speech, not a cough, the session calls `barge` and
/// drops unplayed audio up to `flushed`. A cough lets the reply be heard again.
///
/// Ported from the talk-over gate in the Hermes desktop app (voice-barge-in.ts): ~200 ms of talk-over
/// mutes the reply, TALK_CONFIRM_FRAMES (3) more ~100 ms frames of talking within TALK_OVER_CONFIRM_MS
/// (1500 ms) confirm. The phone's voice activity frames are longer (FluidAudio's detector reads 256 ms
/// at a time), so confirmation counts voiced milliseconds: 3 x 100 ms = 300 ms.
struct VoiceBargeGate: Equatable {
    static let confirmVoicedMs = 300
    static let confirmWindowMs = 1_500

    enum Action: Equatable {
        case none
        /// Silence playback now, without dropping it.
        case mute
        /// It was a cough: let the reply be heard again.
        case unmute
        /// Confirmed: drop unplayed audio, unmute for what comes next, and call `barge` once.
        case barge
    }

    private(set) var mutedAtMs: Int?
    private(set) var voicedMs = 0
    /// After a barge the gate stays quiet until the next reply starts playing.
    private(set) var tripped = false

    var isMuted: Bool { mutedAtMs != nil }

    /// One voice activity frame. `playing` is true while reply audio is coming out of the speaker.
    mutating func frame(voiced: Bool, durationMs: Int, playing: Bool, nowMs: Int) -> Action {
        if tripped { return .none }
        if let expired = expire(nowMs: nowMs), expired != .none {
            // The window ran out on this frame: the reply comes back; a new talk-over mutes it again below.
            if voiced, playing { return restartMute(nowMs: nowMs) }
            return expired
        }
        guard mutedAtMs != nil else {
            return voiced && playing ? restartMute(nowMs: nowMs) : .none
        }
        if voiced { voicedMs += durationMs }
        if voicedMs >= Self.confirmVoicedMs {
            tripped = true
            mutedAtMs = nil
            return .barge
        }
        return .none
    }

    /// The clock moved without a frame (the session's timer): unmute after a cough.
    mutating func tick(nowMs: Int) -> Action { expire(nowMs: nowMs) ?? .none }

    /// A new reply started playing: barge-in is possible again.
    mutating func rearm() {
        tripped = false
        mutedAtMs = nil
        voicedMs = 0
    }

    private mutating func restartMute(nowMs: Int) -> Action {
        mutedAtMs = nowMs
        voicedMs = 0
        return .mute
    }

    private mutating func expire(nowMs: Int) -> Action? {
        guard let muted = mutedAtMs, nowMs - muted >= Self.confirmWindowMs else { return nil }
        mutedAtMs = nil
        voicedMs = 0
        return .unmute
    }
}
