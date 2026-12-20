import Foundation

/// VAD alone cannot tell the user from speaker bleed. Tentative sound never affects playback;
/// a cut requires 300 ms more of voice and recognized words unlike the reply.
struct VoiceBargeGate: Equatable {
    static let confirmVoicedMs = 300
    static let confirmWindowMs = 1_500

    private(set) var candidateAtMs: Int?
    private(set) var voicedMs = 0
    /// After a barge the gate stays quiet until the next reply starts playing.
    private(set) var tripped = false

    mutating func frame(voiced: Bool, durationMs: Int, playing: Bool, nowMs: Int) {
        guard !tripped else { return }
        guard playing else { return cancelCandidate() }
        tick(nowMs: nowMs)
        guard voiced else { return }
        if candidateAtMs == nil { candidateAtMs = nowMs }
        else { voicedMs = min(Self.confirmVoicedMs, voicedMs + durationMs) }
    }

    mutating func confirm(transcript: String, spoken: String, nowMs: Int) -> Bool {
        tick(nowMs: nowMs)
        guard candidateAtMs != nil, voicedMs >= Self.confirmVoicedMs, !spoken.isEmpty,
              VoiceEchoGuard.normalize(transcript).count >= VoiceEchoGuard.minLength,
              !VoiceEchoGuard.isEcho(transcript, spoken: spoken) else { return false }
        tripped = true
        cancelCandidate()
        return true
    }

    mutating func tick(nowMs: Int) {
        if let candidate = candidateAtMs, nowMs - candidate >= Self.confirmWindowMs { cancelCandidate() }
    }

    mutating func rearm() {
        tripped = false
        cancelCandidate()
    }

    mutating func cancelCandidate() {
        candidateAtMs = nil
        voicedMs = 0
    }
}
