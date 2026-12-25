import Foundation
#if os(iOS)
import AVFoundation
#endif

/// Who owns the app's audio session while a reply's audio or video plays in the chat.
///
/// An AVPlayer left alone plays under the app's default category, which the ring/silent switch mutes. So while an
/// inline player plays, the session is `.playback`, and when the last one pauses, ends, fails or leaves the screen
/// the session is released with `.notifyOthersOnDeactivation`, so music he was playing comes back.
///
/// Voice mode and the voice-memo recorder own the session while they run, or borrow it if Standby holds the base.
/// Starting voice pauses every inline clip and releases any inline ownership first. Pure state, so the InlineAudio
/// suite runs it on the Mac.
struct InlineAudioPolicy: Equatable {
    enum Effect: Equatable {
        /// Category `.playback`, then active: sound through the silent switch.
        case takeSession
        /// Inactive, with `.notifyOthersOnDeactivation`.
        case releaseSession
        /// Pause every inline player now: voice is starting.
        case pauseAll
    }

    /// Inline players that are playing or waiting to play.
    private(set) var playing: Set<String> = []
    /// Inline playback set `.playback` and activated the session, and has not released it.
    private(set) var holdsSession = false
    /// Voice mode and the recorder, whether they own or borrow the session.
    private(set) var voiceOwners: Set<String> = []
    private(set) var hasBaseHold = false

    var voiceActive: Bool { !voiceOwners.isEmpty }

    /// Standby takes responsibility for the live session. Forget any inline claim without deactivating it.
    mutating func beginBaseHold() {
        hasBaseHold = true
        holdsSession = false
    }

    /// Called after Standby gives up its session. Restore ordinary inline ownership if a clip needs it.
    mutating func endBaseHold() -> [Effect] {
        guard hasBaseHold else { return [] }
        hasBaseHold = false
        return takeForInlinePlayback()
    }

    /// A player started or is about to. The first one outside a hold or voice takes the session.
    mutating func played(_ id: String) -> [Effect] {
        playing.insert(id)
        return takeForInlinePlayback()
    }

    /// A player paused, ended, failed or went away. The last one out releases what inline playback took.
    mutating func stopped(_ id: String) -> [Effect] {
        playing.remove(id)
        guard playing.isEmpty, holdsSession, !voiceActive, !hasBaseHold else { return [] }
        holdsSession = false
        return [.releaseSession]
    }

    /// Voice is about to configure the session: inline clips stop and the session is handed back before it does.
    mutating func voiceWillStart(_ owner: String) -> [Effect] {
        voiceOwners.insert(owner)
        var effects: [Effect] = playing.isEmpty ? [] : [.pauseAll]
        playing.removeAll()
        if holdsSession {
            holdsSession = false
            effects.append(.releaseSession)
        }
        return effects
    }

    /// Voice ended and released its own session. A clip still playing (started during voice) takes it back.
    mutating func voiceDidEnd(_ owner: String) -> [Effect] {
        voiceOwners.remove(owner)
        return takeForInlinePlayback()
    }

    private mutating func takeForInlinePlayback() -> [Effect] {
        guard !hasBaseHold, !voiceActive, !playing.isEmpty, !holdsSession else { return [] }
        holdsSession = true
        return [.takeSession]
    }
}

/// The app's one policy. Inline players report starting and stopping; voice mode and the recorder report their start
/// and end. `perform` applies the session effects: AVAudioSession in the app, a recorder in the suite.
@MainActor final class InlineAudio {
    static let shared = InlineAudio()

    private(set) var policy = InlineAudioPolicy()
    var perform: (InlineAudioPolicy.Effect) -> Void = { InlineAudio.system($0) }
    private var pausers: [String: () -> Void] = [:]

    /// Call before `play()`, so the category is set before any sound starts. `pause` stops this player for voice.
    func played(_ id: String, pause: @escaping () -> Void) {
        pausers[id] = pause
        run(policy.played(id))
    }

    func stopped(_ id: String) {
        pausers[id] = nil
        run(policy.stopped(id))
    }

    /// Voice mode or the recorder began to use the session, or the last of them ended. Standby listens to this.
    var onVoice: ((Bool) -> Void)?

    func voiceWillStart(_ owner: String) { run(policy.voiceWillStart(owner)); onVoice?(true) }
    func voiceDidEnd(_ owner: String) { run(policy.voiceDidEnd(owner)); onVoice?(policy.voiceActive) }

    var hasBaseHold: Bool { policy.hasBaseHold }
    func beginBaseHold() { policy.beginBaseHold() }
    func endBaseHold() { run(policy.endBaseHold()) }

    private func run(_ effects: [InlineAudioPolicy.Effect]) {
        for effect in effects {
            guard effect == .pauseAll else { perform(effect); continue }
            let all = pausers
            pausers = [:]
            for pause in all.values { pause() }
        }
    }

    nonisolated static func system(_ effect: InlineAudioPolicy.Effect) {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        switch effect {
        case .takeSession:
            try? session.setCategory(.playback, mode: .default)
            try? session.setActive(true)
        case .releaseSession:
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        case .pauseAll:
            break
        }
        #endif
    }
}

/// What the inline player says: the clock on screen, the same time for VoiceOver, and the system's reason when a clip
/// can't play. Foundation only, so the InlineAudio suite checks it on the Mac.
enum MediaWords {
    /// 0:07, 12:05, 1:02:03.
    static func clock(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite else { return "--:--" }
        let s = max(0, Int(seconds.rounded(.down)))
        let (h, m, r) = (s / 3600, s / 60 % 60, s % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, r) : String(format: "%d:%02d", m, r)
    }

    /// "7 seconds", "1 minute 5 seconds": VoiceOver reads these better than 1:05.
    static func spoken(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite else { return "unknown length" }
        let s = max(0, Int(seconds.rounded(.down)))
        let (h, m, r) = (s / 3600, s / 60 % 60, s % 60)
        var parts: [String] = []
        if h > 0 { parts.append("\(h) hour\(h == 1 ? "" : "s")") }
        if m > 0 { parts.append("\(m) minute\(m == 1 ? "" : "s")") }
        if r > 0 || parts.isEmpty { parts.append("\(r) second\(r == 1 ? "" : "s")") }
        return parts.joined(separator: " ")
    }

    /// The system's own words and codes, so a screenshot from the phone names the cause:
    /// "Cannot Open. This media format is not supported. (AVFoundation -11828, -12847)".
    static func reason(_ error: Error?) -> String {
        guard let error else { return "The player stopped without saying why." }
        let e = error as NSError
        var words = e.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if let why = e.localizedFailureReason?.trimmingCharacters(in: .whitespacesAndNewlines), !why.isEmpty,
           !words.contains(why) {
            words += (words.hasSuffix(".") ? " " : ". ") + why
        }
        var codes = "\(short(e.domain)) \(e.code)"
        if let under = e.userInfo[NSUnderlyingErrorKey] as? NSError {
            codes += under.domain == e.domain ? ", \(under.code)" : ", \(short(under.domain)) \(under.code)"
        }
        return "\(words) (\(codes))"
    }

    private static func short(_ domain: String) -> String {
        switch domain {
        case NSURLErrorDomain: return "URL"
        case NSOSStatusErrorDomain: return "OSStatus"
        default: return domain.hasSuffix("ErrorDomain") ? String(domain.dropLast("ErrorDomain".count)) : domain
        }
    }
}
