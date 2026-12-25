import Foundation

/// Standby's settings (docs/voice/STANDBY.md, section 9), kept in the app's defaults. Turn Standby on and off through
/// `StandbyCenter.setEnabled`, which also arms or lets go; writing the key alone does neither.
struct StandbySettings {
    private enum Key {
        static let enabled = "hm.standby.enabled"
        static let phrase = "hm.standby.phrase"
        static let variants = "hm.standby.variants"
        static let chat = "hm.standby.chat"
        static let earcon = "hm.standby.earcon"
        static let recipe = "hm.standby.recipe"
        static let airPodsMicrophone = "hm.standby.airpodsMic"
        static let tuning = "hm.standby.tuning"
    }

    static let defaultPhrase = "Hey Prometheus"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var enabled: Bool {
        get { defaults.bool(forKey: Key.enabled) }
        nonmutating set { defaults.set(newValue, forKey: Key.enabled) }
    }
    var phrase: String {
        get { defaults.string(forKey: Key.phrase) ?? Self.defaultPhrase }
        nonmutating set { defaults.set(newValue, forKey: Key.phrase) }
    }
    /// The speech model's own spellings of his takes. Text only: no audio is kept.
    var variants: [String] {
        get { defaults.stringArray(forKey: Key.variants) ?? [] }
        nonmutating set { defaults.set(newValue, forKey: Key.variants) }
    }
    /// `new`, or one chat as `<bot>/<session>`. See `StandbyTarget`.
    var chat: String {
        get { defaults.string(forKey: Key.chat) ?? "new" }
        nonmutating set { defaults.set(newValue, forKey: Key.chat) }
    }
    var earcon: Bool {
        get { defaults.object(forKey: Key.earcon) == nil || defaults.bool(forKey: Key.earcon) }
        nonmutating set { defaults.set(newValue, forKey: Key.earcon) }
    }
    var recipeID: String? {
        get { defaults.string(forKey: Key.recipe) }
        nonmutating set { defaults.set(newValue, forKey: Key.recipe) }
    }
    var airPodsMicrophone: Bool {
        get { defaults.bool(forKey: Key.airPodsMicrophone) }
        nonmutating set { defaults.set(newValue, forKey: Key.airPodsMicrophone) }
    }
    /// The Mac's last answer to `GET /m/standby/config`, as JSON.
    var tuningData: Data? {
        get { defaults.data(forKey: Key.tuning) }
        nonmutating set { defaults.set(newValue, forKey: Key.tuning) }
    }

    var phrases: WakePhraseSet { WakePhraseSet(phrase: phrase, variants: variants) }

    /// The recipe the next arming uses: the Mac's if it names one, then the one kept on this phone, then the AirPods
    /// switch, then the safe default. An id this build does not know counts as none.
    func recipe(from tuning: StandbyTuning) -> StandbyRecipe {
        tuning.recipe ?? .named(recipeID) ?? (airPodsMicrophone ? .parMixHQ : .parMix)
    }
}

/// Where a conversation from Standby goes: a new chat on the default bot, or one pinned chat.
struct StandbyTarget: Equatable, Sendable {
    var profile: String?
    var session: String?

    init(profile: String?, session: String?) { (self.profile, self.session) = (profile, session) }

    /// `setting` is `hm.standby.chat`: `new`, or `<bot>/<session>`, the form `ChatRef.id` has.
    init(_ setting: String) {
        guard let slash = setting.firstIndex(of: "/") else { self.init(profile: nil, session: nil); return }
        self.init(profile: String(setting[..<slash]), session: String(setting[setting.index(after: slash)...]))
    }
}

/// What the owner's Mac tunes without a new build (section 14).
struct StandbyTuning: Equatable, Sendable {
    var wake = WakeTuning.standard
    /// Used from the next arming in the foreground (P2).
    var recipe: StandbyRecipe?
    var beatEvery = 600.0

    static let standard = Self()
}

extension StandbyTuning {
    /// Reads the answer of `GET /m/standby/config`. A key this build does not know, a value of the wrong type and an
    /// answer of another version all count as the default.
    init(answer: Data?) {
        self = .standard
        guard let answer, let root = (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any],
              (root["v"] as? NSNumber)?.intValue == 1, let keys = root["tuning"] as? [String: Any] else { return }
        wake = Self.wake(keys)
        recipe = .named(keys["recipe"] as? String)
        if let seconds = Self.number(keys, "beat_every_s") { beatEvery = min(3_600, max(60, seconds)) }
    }

    /// The one place where the Mac's names meet the detector's.
    private static func wake(_ keys: [String: Any]) -> WakeTuning {
        var out = WakeTuning.standard
        if let value = number(keys, "threshold") { out.threshold = Float(value) }
        if let value = number(keys, "first_look_s") { out.firstLook = value }
        if let value = number(keys, "look_every_s") { out.lookEvery = value }
        if let value = number(keys, "stop_after_s") { out.stopAfter = value }
        if let value = number(keys, "tail_every_s") { out.tailEvery = value }
        if let value = number(keys, "cooldown_s") { out.cooldown = value }
        if let value = number(keys, "lead_ms") { out.leadMs = Int(min(500, max(0, value))) }
        if let value = number(keys, "gate_open") { out.gateOpen = Float(value) }
        if let value = number(keys, "gate_close") { out.gateClose = Float(value) }
        return out.clamped()
    }

    /// `true` is a number to Foundation, and not one here.
    private static func number(_ keys: [String: Any], _ name: String) -> Double? {
        guard let value = keys[name] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        return value.doubleValue
    }
}

// MARK: what teaching left

extension StandbySettings {
    private static let takesKey = "hm.standby.takes"

    /// The spelling of each good take, in order, so that "3 of 5" is still true tomorrow. `variants`, which is what the
    /// detector gets, follows from it: each spelling once, without the phrase as he typed it.
    var takes: [String] {
        get { defaults.stringArray(forKey: Self.takesKey) ?? variants }
        nonmutating set {
            defaults.set(newValue, forKey: Self.takesKey)
            let typed = WakeText.normalize(phrase)
            variants = newValue.reduce(into: []) { if $1 != typed, !$0.contains($1) { $0.append($1) } }
        }
    }
}
