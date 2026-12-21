import Foundation
#if canImport(ZoneCoreVoice)
import ZoneCoreVoice
#endif

/// Voice mode's settings (Settings > Voice): the speech service's voice and default tone. Stored in the app's
/// defaults and read when a session starts. Nothing is sent until he picks one, so the Mac's own default
/// (PrometheusVoice `config/voice.json`) applies until then.
enum VoiceSettings {
    enum Voice: String, CaseIterable, Identifiable, Sendable {
        case female, male
        var id: String { rawValue }
        var label: String { self == .female ? "Female" : "Male" }
        /// The speech service's name for it: Caramel-2's two voices.
        var serviceName: String { "caramel-2-" + rawValue }
    }

    /// Caramel-2's styles, less "shout": a default that shouts every reply is never wanted.
    enum Tone: String, CaseIterable, Identifiable, Sendable {
        case normal, thinking, happy, excited, serious
        var id: String { rawValue }
        var label: String {
            switch self {
            case .normal: return "Normal"
            case .thinking: return "Thoughtful"
            case .happy: return "Warm"
            case .excited: return "Lively"
            case .serious: return "Serious"
            }
        }
    }

    static let voiceKey = "hm.voice.voice"
    static let toneKey = "hm.voice.tone"
    static let replyPaceKey = "hm.voice.replyPace"
    static let talkModeKey = "hm.voice.talkMode"
    static let headsetMicrophoneKey = "hm.voice.headsetMicrophone"
    static let echoCancellationKey = "hm.voice.echoCancellation"

    static var useHeadsetMicrophone: Bool { UserDefaults.standard.bool(forKey: headsetMicrophoneKey) }
    static var echoCancellation: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: echoCancellationKey) == nil || defaults.bool(forKey: echoCancellationKey)
    }

    static var replyPace: VoiceReplyPace {
        UserDefaults.standard.string(forKey: replyPaceKey).flatMap(VoiceReplyPace.init) ?? .default
    }

    static var talkMode: VoiceTalkMode {
        UserDefaults.standard.string(forKey: talkModeKey).flatMap(VoiceTalkMode.init) ?? .handsFree
    }

    /// Whether the recognizer's own end-of-utterance may end a hands-free turn before the silence hold
    /// (`VoiceEndpointTracker`). Not a setting: it is on for everyone. A Debug build launched with `-HMVoiceEOU 0`
    /// turns it off, for tests that need the plain hold.
    static var endOfUtteranceAssist: Bool {
        #if DEBUG
        let flags = UserDefaults.standard
        if flags.object(forKey: "HMVoiceEOU") != nil { return flags.bool(forKey: "HMVoiceEOU") }
        #endif
        return true
    }

    /// Whether hands-free turns send drafts to a bridge that lists `voice_draft_v1` (contract v1.4, "Drafts"). Not a
    /// setting: on for everyone. A Debug build launched with `-HMVoiceDraft 0` turns it off, for tests.
    static var sendsDrafts: Bool {
        #if DEBUG
        let flags = UserDefaults.standard
        if flags.object(forKey: "HMVoiceDraft") != nil { return flags.bool(forKey: "HMVoiceDraft") }
        #endif
        return true
    }

    /// What the picker shows: his choice, or the service's shipped default.
    static var voice: Voice { chosenVoice ?? .female }
    static var tone: Tone { chosenTone ?? .normal }

    /// His choice, nil until he makes one.
    static var chosenVoice: Voice? { UserDefaults.standard.string(forKey: voiceKey).flatMap(Voice.init) }
    static var chosenTone: Tone? { UserDefaults.standard.string(forKey: toneKey).flatMap(Tone.init) }

    /// Who made what voice mode runs on, for Settings and THIRD_PARTY_NOTICES.md. The recognizer's license is
    /// NVIDIA's own (read from its model card on 2026-12-19), not CC BY 4.0.
    static let attribution = """
        Speech recognition runs on this iPhone: Parakeet Realtime EOU 120M, licensed by NVIDIA Corporation under the \
        NVIDIA Open Model License, and Silero VAD (MIT), both converted to Core ML by FluidInference and run with \
        FluidAudio (Apache 2.0). Personal words and interruption handling come from Zone (MIT).
        """
}

/// The personal words (Settings > Voice > Personal words): names and terms the vocabulary pass spells his way. Kept
/// in Zone's `PersonalVocabulary` file, the one `VoiceTextPass` reads when voice mode starts.
@MainActor @Observable
final class VoiceWords {
    private(set) var words: [String] = []
    /// The last save that failed, in a plain line.
    var problem: String?
    @ObservationIgnored private let store: PersonalVocabulary?

    init(store: PersonalVocabulary? = VoiceTextPass.vocabulary()) {
        self.store = store
        reload()
    }

    func reload() {
        words = (try? store?.words()) ?? []
    }

    /// Adds one word or name; false when there was nothing to add.
    @discardableResult
    func add(_ raw: String) -> Bool {
        let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, let store else { return false }
        do {
            words = try store.add([word])
            problem = nil
            return true
        } catch {
            problem = "That word couldn’t be saved: \(error.localizedDescription)"
            return false
        }
    }

    func remove(_ word: String) {
        guard let store else { return }
        do {
            words = try store.save(words.filter { $0 != word }, replacing: words)
            problem = nil
        } catch {
            problem = "That word couldn’t be removed: \(error.localizedDescription)"
        }
    }
}
