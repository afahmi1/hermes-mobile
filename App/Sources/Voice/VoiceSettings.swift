import Foundation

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

    /// What the picker shows: his choice, or the service's shipped default.
    static var voice: Voice { chosenVoice ?? .female }
    static var tone: Tone { chosenTone ?? .normal }

    /// His choice, nil until he makes one.
    static var chosenVoice: Voice? { UserDefaults.standard.string(forKey: voiceKey).flatMap(Voice.init) }
    static var chosenTone: Tone? { UserDefaults.standard.string(forKey: toneKey).flatMap(Tone.init) }
}
