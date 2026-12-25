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
        /// Reserved (docs/voice/STANDBY.md, section 5). Nothing reads it or writes it.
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
    /// The Mac's last answer to `GET /m/standby/config`, as JSON.
    var tuningData: Data? {
        get { defaults.data(forKey: Key.tuning) }
        nonmutating set { defaults.set(newValue, forKey: Key.tuning) }
    }

    var phrases: WakePhraseSet { WakePhraseSet(phrase: phrase, variants: variants) }

    /// The recipe the next arming uses: the Mac's if it names one, then the one kept on this phone, then the safe default.
    /// An id this build does not know counts as none.
    func recipe(from tuning: StandbyTuning) -> StandbyRecipe { tuning.recipe ?? .named(recipeID) ?? .parMix }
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
    /// How the microphone comes back after an interruption. Used from the next try on.
    var resume = StandbyResumePlan()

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
        if let order = (keys["resume_order"] as? String).flatMap(StandbyResumePlan.Order.init) { resume.order = order }
        if let when = (keys["resume_deactivate"] as? String).flatMap(StandbyResumePlan.Deactivation.init) { resume.deactivation = when }
        let starts = StandbyResumePlan.startsAllowed
        if let count = Self.number(keys, "resume_starts") { resume.starts = Int(min(Double(starts.upperBound), max(Double(starts.lowerBound), count))) }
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

// MARK: Settings > Voice > Wake phrase

/// What the section shows, worked out from facts, so that a test can ask for every state (section 9). The words are his:
/// "wake phrase" and "listening model". Standby, detector and enrollment are ours and stay off the screen.
struct WakePhrasePanel: Equatable, Sendable {
    enum Microphone: Sendable { case notAsked, off, allowed }
    /// What has to be on the phone: voice mode's speech model, and the one that hears the phrase.
    enum Model: String, CaseIterable, Identifiable, Sendable {
        case speech, listening
        var id: Self { self }
        var name: String { self == .speech ? "speech model" : "listening model" }
    }
    enum Files: Equatable, Sendable { case missing, downloading(Double), failed(String), installed }

    var enabled = false
    var state = StandbyState.off
    var need: StandbyNeed?
    var microphone = Microphone.allowed
    var files: [Model: Files] = [.speech: .installed, .listening: .installed]
    var phrase = StandbySettings.defaultPhrase
    var takes: [String] = []

    /// Hidden completely unless the bridge lists it. A Mac that does not answer lists nothing, and he has to be able to turn
    /// off what he turned on.
    static func isShown(listed: Bool?, enabled: Bool) -> Bool { listed ?? enabled }

    /// One plain line and one button.
    struct Step: Equatable, Sendable {
        var text: String, action: String
        var progress: Double?
    }

    /// The one thing to settle next. `need` comes from the center, one at a time and in the order he settles them.
    var step: Step? {
        guard enabled, let need else { return nil }
        switch need {
        case .signIn: return Step(text: "Sign in to your Mac first.", action: "Sign In")
        case .phrase: return Step(text: "This wake phrase can’t be used. Choose another one.", action: "Change It")
        case .microphone:
            return microphone == .off ? Step(text: "The microphone is off for Prometheus. Turn it on in the Settings app.", action: "Open Settings")
                : Step(text: "Prometheus needs the microphone to hear your phrase.", action: "Allow Microphone")
        case .voiceModels: return files[.speech] == .installed ? nil : row(.speech)
        case .wakeModels: return files[.listening] == .installed ? nil : row(.listening)
        case .aiConsent: return Step(text: "What you say goes to this chat’s AI provider. Prometheus asks you first.", action: "Review")
        case .unreachable: return Step(text: "Your Mac isn’t answering. The wake phrase turns on when it does.", action: "Try Again")
        case .bridge: return Step(text: "Your Mac doesn’t offer the wake phrase right now.", action: "Try Again")
        }
    }

    /// The model the step is about, which then has no second row further down.
    var stepModel: Model? { step == nil ? nil : need == .voiceModels ? .speech : need == .wakeModels ? .listening : nil }

    func row(_ model: Model) -> Step {
        switch files[model] ?? .missing {
        case .missing: return Step(text: "\(model == .speech ? "Voice mode’s" : "The") \(model.name) isn’t on this iPhone yet.", action: "Download")
        case .downloading(let part): return Step(text: "Downloading the \(model.name): \(Int((part * 100).rounded(.down)))%", action: "Stop", progress: part)
        case .failed(let why): return Step(text: why, action: "Try Again")
        case .installed: return Step(text: model == .speech ? "On this iPhone" : "About 550 MB", action: "Delete")
        }
    }

    /// The question before a download. The listening model's sizes are `FluidWakeDetector`'s: the files, and with them
    /// what Core ML builds from them.
    static func question(_ model: Model) -> (title: String, message: String) {
        let size = model == .speech ? VoiceBarText.size(VoiceModelStore.downloadEstimateBytes) + " to download. Voice mode uses it too."
            : "104 MB to download, about 550 MB on the phone. It listens on this iPhone and sends nothing."
        return ("Download the \(model.name)?", size)
    }

    struct Line: Equatable, Sendable {
        enum Tone: Sendable { case on, waiting, paused, failed }
        var text: String, tone: Tone
        /// Trying again can help.
        var again = false
    }

    /// What it is doing, once nothing is missing.
    var line: Line? {
        guard enabled, step == nil else { return nil }
        switch state {
        case .off, .arming: return Line(text: "Starting…", tone: .waiting)
        case .listening: return Line(text: "Listening for “\(phrase)”.", tone: .on)
        case .conversation: return Line(text: "In a conversation.", tone: .on)
        case .paused(.interrupted): return Line(text: "Paused: another app has the microphone.", tone: .paused, again: true)
        case .paused(.call): return Line(text: "Paused during your call.", tone: .paused)
        case .paused(.needsForeground): return Line(text: "Paused: the microphone didn’t come back.", tone: .paused, again: true)
        case .paused(.borrowerBusy): return Line(text: "Paused while voice mode or a recording runs.", tone: .paused)
        case .failed(.audio): return Line(text: "The microphone couldn’t start.", tone: .failed, again: true)
        case .failed(.detector): return Line(text: "The listening model isn’t working.", tone: .failed, again: true)
        }
    }

    var taught: String { takes.isEmpty ? "Not yet" : "\(min(takes.count, StandbyTeacher.goal)) of \(StandbyTeacher.goal)" }
    var canTeach: Bool { files[.listening] == .installed && WakePhraseCheck.problem(phrase) == nil }

    var teachLine: String {
        if !canTeach { return "Needs the listening model first." }
        if takes.isEmpty { return "Without this it hears you less often. Say it five times and it learns how you sound." }
        // Only how many: spelled out they are a paragraph of odd words, and the teaching screen shows each with its delete button.
        let learned = Self.rows(phrase: phrase, takes: takes).filter { $0.kind == .learned }.count
        return learned == 0 ? "It hears it just as you typed it." : "It also listens for \(learned == 1 ? "one way" : "\(learned) ways") you say it."
    }

    /// The five rows of the teaching screen.
    struct TakeRow: Equatable, Identifiable, Sendable {
        enum Kind: Sendable { case learned, asTyped, repeated, next, later }
        let id: Int, kind: Kind
        var spelling = ""

        var text: String {
            switch kind {
            case .learned: return "It listens for this too."
            case .asTyped: return "Just as you typed it."
            case .repeated: return "Same as before."
            case .next, .later: return ""
            }
        }
    }

    static func rows(phrase: String, takes: [String]) -> [TakeRow] {
        let typed = WakeText.normalize(phrase)
        return (0..<max(StandbyTeacher.goal, takes.count)).map { index in
            guard index < takes.count else { return TakeRow(id: index + 1, kind: index == takes.count ? .next : .later) }
            let spelling = takes[index]
            return TakeRow(id: index + 1, kind: spelling == typed ? .asTyped : takes[..<index].contains(spelling) ? .repeated : .learned, spelling: spelling)
        }
    }

    /// What stays true, at the bottom of the section.
    static let truths = "The orange dot stays on while it listens. It uses some battery. After you restart the iPhone or close Prometheus, open "
        + "Prometheus once to turn it back on."
    /// The licence asks for this one (CC BY 4.0).
    static let attribution = "The listening model is Parakeet CTC 110M by NVIDIA Corporation (CC BY 4.0), converted to Core ML by FluidInference."
}

// MARK: the words for what the teacher and the phrase check return

extension WakePhraseCheck.Problem {
    var text: String {
        switch self {
        case .empty: return "Type a wake phrase."
        case .hasNumbers: return "Write numbers as words."
        case .tooShort(let letters): return "Too short: \(letters) letter\(letters == 1 ? "" : "s"). Use at least \(WakePhraseCheck.fewestLetters), or other talk will set it off."
        case .tooLong: return "Too long. Use \(WakePhraseCheck.mostLetters) letters at most."
        case .tooCommon: return "These are everyday words. Add a name or an unusual word."
        case .unspellable: return "Use plain English letters."
        }
    }
}

extension WakeEnrollment.Refusal {
    var text: String {
        switch self {
        case .nothingHeard: return "Heard nothing. Tap, then say it out loud."
        case .unlike: return "That didn’t sound like the phrase. Say only the phrase."
        case .unusable: return "Not clear enough to use. Say it again."
        }
    }
}

extension StandbyTeacher.Problem {
    var text: String {
        switch self {
        case .phrase: return "This wake phrase can’t be used. Go back and choose another one."
        case .microphoneOff: return "Prometheus needs the microphone. Allow it in the Settings app."
        case .modelMissing: return "The listening model isn’t on this iPhone yet. Go back and download it."
        case .busy: return "The microphone is in use. End the call, voice mode or recording first."
        case .model: return "The listening model couldn’t start."
        case .microphone: return "The microphone stopped."
        }
    }
}

extension StandbyTeacher {
    /// The big button. Nil: nothing to tap now, and `waiting` says why.
    var action: String? {
        switch stage {
        case .closed, .done: return takes.isEmpty ? "Start" : takes.count < Self.goal ? "Continue" : "Teach Again"
        case .ready: return "Tap, Then Say It"
        case .stopped(.microphoneOff): return "Open Settings"
        case .stopped: return "Try Again"
        case .opening, .recording, .spelling: return nil
        }
    }

    var waiting: String { stage == .recording ? "Listening…" : stage == .spelling ? "One moment…" : "Getting ready…" }

    /// He taught it all five, and no lesson is on. Then nothing on the screen waits for him.
    var hasAll: Bool { (stage == .closed || stage == .done) && takes.count >= Self.goal }

    /// One line under the button, when there is something to say. `listening`: a wake would be acted on right now.
    nonisolated static func note(_ stage: Stage, listening: Bool) -> String? {
        switch stage {
        case .stopped(let problem): return problem.text
        case .done: return "That’s all five. " + (listening ? "Say it now to try it." : "It knows how you say it.")
        case .closed, .opening, .ready, .recording, .spelling: return nil
        }
    }

    /// The row of the take he is at.
    var hint: String {
        if case .refused(let why) = last { return why.text }
        return stage == .ready || stage == .recording ? "Say it once, the way you will use it." : ""
    }
}

// MARK: the live side of the section

/// Reads the center, the settings and the phone for the section, and does what its buttons say. One for the whole app, so
/// that a download goes on when he leaves the screen.
@MainActor @Observable
final class WakePhraseStore {
    typealias Model = WakePhrasePanel.Model

    /// What only the phone, or the rest of the app, can do. The demo has its own.
    struct Phone {
        var microphone: () -> WakePhrasePanel.Microphone
        var askMicrophone: () async -> Void
        var openSettings: () -> Void
        var signIn: () -> Void
        var askConsent: () async -> Void
        /// Returns once the Mac has answered, or has not.
        var callMac: () async -> Void
        var isInstalled: (Model) -> Bool
        var download: (Model, @escaping @Sendable (Double) -> Void) async throws -> Void
        var deleteListeningModel: () throws -> Void
        var phraseProblem: (String) -> WakePhraseCheck.Problem?
    }

    /// A failed download, in his words.
    struct Failure: Error { let text: String }

    enum Proposal: Equatable { case unchanged, refused(WakePhraseCheck.Problem), asks, accepted }

    let teacher: StandbyTeacher
    private(set) var enabled = false
    private(set) var phrase: String
    private(set) var target: StandbyTarget
    private(set) var microphone = WakePhrasePanel.Microphone.notAsked
    private(set) var files: [Model: WakePhrasePanel.Files] = [:]
    private(set) var deleteProblem: String?
    /// The button of the step is at work.
    private(set) var settling = false
    var earcon: Bool { didSet { settings.earcon = earcon } }

    @ObservationIgnored let center: StandbyCenter
    @ObservationIgnored private let settings: StandbySettings
    @ObservationIgnored private let phone: Phone
    @ObservationIgnored private var downloads: [Model: Task<Void, Never>] = [:]

    init(center: StandbyCenter, settings: StandbySettings, phone: Phone) {
        (self.center, self.settings, self.phone) = (center, settings, phone)
        (teacher, phrase, earcon, target) = (center.makeTeacher(), settings.phrase, settings.earcon, StandbyTarget(settings.chat))
        look()
    }

    var panel: WakePhrasePanel {
        WakePhrasePanel(enabled: enabled, state: center.state == .off ? center.waitsFor.map(StandbyState.paused) ?? .off : center.state,
                        need: center.need, microphone: microphone, files: files, phrase: phrase, takes: teacher.takes)
    }

    /// When the section shows and when he comes back to the app: a permission or a file may be different.
    func look() {
        (enabled, phrase, target, microphone) = (settings.enabled, settings.phrase, StandbyTarget(settings.chat), phone.microphone())
        for model in Model.allCases where downloads[model] == nil {
            if phone.isInstalled(model) { files[model] = .installed } else if files[model] == nil || files[model] == .installed { files[model] = .missing }
        }
    }

    // MARK: the switch and the step under it

    func turn(_ on: Bool) {
        center.setEnabled(on)
        look()
    }

    /// The button of the step. A download asks its question on the screen first, and a phrase is changed in its field.
    func settle() async {
        guard !settling, enabled, let need = center.need else { return }
        settling = true
        switch need {
        case .signIn: phone.signIn()
        case .microphone: if microphone == .notAsked { await phone.askMicrophone() } else { phone.openSettings() }
        case .aiConsent: await phone.askConsent()
        case .unreachable, .bridge: await phone.callMac()
        case .phrase, .voiceModels, .wakeModels: break
        }
        settling = false
        look()
        center.recheck()
    }

    /// Opening the app is what starts it again, and he has it open.
    func again() { center.appPhase(.active) }

    /// The teaching screen's button. iOS asks about the microphone once, so that comes first.
    func teach() async {
        if phone.microphone() == .notAsked { await phone.askMicrophone() }
        look()
        teacher.begin()
    }

    // MARK: the models

    func download(_ model: Model) {
        guard downloads[model] == nil else { return }
        files[model] = .downloading(0)
        downloads[model] = Task { [weak self, phone] in
            var problem: String?
            do {
                try await phone.download(model) { part in Task { @MainActor in self?.arrived(part, of: model) } }
            } catch {
                problem = Task.isCancelled ? nil : (error as? Failure)?.text ?? "The download stopped. Check the connection and try again."
            }
            self?.ended(model, problem, stopped: Task.isCancelled)
        }
    }

    /// What has arrived stays for the next try.
    func stop(_ model: Model) { downloads[model]?.cancel() }

    /// The wake phrase cannot work without it, so it goes off first.
    func deleteListeningModel() {
        if enabled { turn(false) }
        teacher.close()
        do {
            try phone.deleteListeningModel()
            deleteProblem = nil
        } catch {
            deleteProblem = "The listening model couldn’t be deleted: \(error.localizedDescription)"
        }
        look()
        if deleteProblem == nil, files[.listening] == .installed { deleteProblem = "The listening model couldn’t be deleted." }
    }

    private func arrived(_ part: Double, of model: Model) {
        guard downloads[model] != nil, case .downloading(let before) = files[model], part > before else { return }
        files[model] = .downloading(min(1, part))
    }

    private func ended(_ model: Model, _ problem: String?, stopped: Bool) {
        downloads[model] = nil
        files[model] = problem.map(WakePhrasePanel.Files.failed) ?? .missing
        if problem == nil { look() }
        if problem == nil, !stopped, files[model] != .installed { files[model] = .failed("The \(model.name) didn’t arrive whole. Try again.") }
        center.recheck()
    }

    // MARK: the phrase and the chat

    /// What he typed. `asks`: another phrase forgets what it learned from his voice, so he says yes first (`accept`).
    func propose(_ typed: String) -> Proposal {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = phone.phraseProblem(text) { return .refused(problem) }
        if text == phrase { return .unchanged }
        if !teacher.takes.isEmpty, WakeText.normalize(text) != WakeText.normalize(phrase) { return .asks }
        accept(text)
        return .accepted
    }

    func accept(_ typed: String) {
        teacher.change(phrase: typed.trimmingCharacters(in: .whitespacesAndNewlines))
        look()
    }

    /// Nil: a new chat. Another chat can have another AI provider, so what he allowed is looked at again, armed or not.
    func pin(_ chat: String?) {
        settings.chat = chat ?? "new"
        look()
        center.appPhase(.active)
    }
}

#if DEBUG || HM_VOICE_DEMO
/// `-HMStandbyDemo <scene>`: the section with a pretend phone, Mac and microphone around the real center and teacher, for
/// screenshots, the UI tests and the host tests. `off` has everything still to settle, so its switch starts the walk.
@MainActor
final class WakePhraseDemo {
    enum Scene: String, CaseIterable, Sendable {
        case off, signin, microphone, denied, speech, model, consent, mac, downloading, retry, untaught, teaching, listening, paused, failed
    }

    static let shared = UserDefaults.standard.string(forKey: "HMStandbyDemo").flatMap(Scene.init).map { WakePhraseDemo($0) }

    /// What this phone and its Mac still lack.
    private final class World { var lacking: Set<StandbyNeed> = [], failed = false }

    let store: WakePhraseStore
    var lacking: Set<StandbyNeed> { world.lacking }
    private let world: World

    /// `tenth`: how long a tenth of a second of its microphone takes.
    init(_ scene: Scene, tenth: Duration = .milliseconds(100)) {
        let all: Set<StandbyNeed> = [.signIn, .microphone, .voiceModels, .wakeModels, .aiConsent, .unreachable]
        let one: [Scene: StandbyNeed] = [.signin: .signIn, .microphone: .microphone, .denied: .microphone, .speech: .voiceModels, .model: .wakeModels,
                                         .consent: .aiConsent, .mac: .unreachable, .downloading: .wakeModels, .retry: .wakeModels]
        let world = World()
        self.world = world
        world.lacking = scene == .off ? all : one[scene].map { [$0] } ?? []
        let name = "hm.standby.demo", defaults = UserDefaults(suiteName: name)!, settings = StandbySettings(defaults: defaults)
        defaults.removePersistentDomain(forName: name)
        settings.enabled = scene != .off
        if [.teaching, .paused, .listening, .failed].contains(scene) {
            settings.takes = Array(["hey promethius", "hey promesus", "hey prometheus", "they prometheus", "hey promethius"].prefix(scene == .teaching ? 2 : 5))
        }
        let audio = DemoMicrophone(scene, tenth: tenth)
        func has(_ need: StandbyNeed) -> Bool { !world.lacking.contains(need) }
        func settle(_ need: StandbyNeed) { world.lacking.remove(need) }
        let needs: [WakePhrasePanel.Model: StandbyNeed] = [.speech: .voiceModels, .listening: .wakeModels]
        let center = StandbyCenter(StandbyDependencies(
            audio: audio, settings: settings, clock: SystemVoiceClock(), reporter: StandbyReporter(post: { nil }), makeDetector: { DemoSpeller() },
            checks: StandbyChecks(signedIn: { has(.signIn) }, microphoneAllowed: { has(.microphone) }, voiceModelsInstalled: { has(.voiceModels) },
                                  wakeModelsInstalled: { has(.wakeModels) }, consentGiven: { has(.aiConsent) }),
            capabilities: { has(.unreachable) ? BridgeCapabilities(features: ["voice_v1", "standby_v1"], deviceID: "demo", manageDevices: false) : nil },
            tuning: { Data() }, converse: { _ in }))
        store = WakePhraseStore(center: center, settings: settings, phone: .init(
            microphone: { has(.microphone) ? .allowed : scene == .denied ? .off : .notAsked },
            askMicrophone: { settle(.microphone) }, openSettings: { settle(.microphone) }, signIn: { settle(.signIn) }, askConsent: { settle(.aiConsent) },
            callMac: { try? await Task.sleep(for: tenth * 5); settle(.unreachable) },
            isInstalled: { has(needs[$0]!) },
            download: { model, progress in
                for step in 1...20 where scene != .downloading || step <= 8 { try await Task.sleep(for: tenth); progress(Double(step) / 20) }
                if scene == .downloading { try await Task.sleep(for: .seconds(600)) }
                if scene == .retry, !world.failed { world.failed = true; throw URLError(.networkConnectionLost) }
                settle(needs[model]!)
            },
            deleteListeningModel: { world.lacking.insert(.wakeModels) }, phraseProblem: WakePhraseCheck.problem))
        if scene == .downloading || scene == .retry { store.download(.listening) }
        center.appPhase(.active)
    }
}

/// Says the phrase once every 2.4 s in a quiet room, for as long as somebody listens.
@MainActor
private final class DemoMicrophone: StandbyAudio {
    var onEvent: ((StandbyAudioEvent) -> Void)?
    var onFault: ((StandbyFault, StandbyFault.Site) -> Void)?
    let readings = StandbyReadings()
    private let scene: WakePhraseDemo.Scene, tenth: Duration
    private var voice: Task<Void, Never>?

    init(_ scene: WakePhraseDemo.Scene, tenth: Duration) { (self.scene, self.tenth) = (scene, tenth) }

    func watch() {}
    func checkCall() {}
    func arm(_ recipe: StandbyRecipe, samples: @escaping @Sendable ([Float]) -> Void) async -> StandbyFault? {
        if scene == .failed { return StandbyFault(code: -1) }
        voice = Task { [tenth] in
            var tick = 0
            while !Task.isCancelled {
                let level: Float = (3..<13).contains(tick % 24) ? 0.2 : 0.001
                samples((0..<1_600).map { $0 % 2 == 0 ? level : -level })
                tick += 1
                try? await Task.sleep(for: tenth)
            }
        }
        if scene == .paused { onEvent?(.callBegan) }
        return nil
    }
    func resume(_ plan: StandbyResumePlan, more: Bool) async -> StandbyTry { plan.run(more: more, now: { 0 }) { _ in nil } }
    func restart() async -> StandbyFault? { nil }
    func checkRoute() {}
    func halt() {}
    func disarm() { voice?.cancel() }
}

/// Never wakes. The second take of a lesson is one it cannot use.
private actor DemoSpeller: WakeSpelling {
    private var next = ["hey promesus", nil, "hey prometheus", "they prometheus", "hey prometias", "hey promethius"]

    func prepare(_ phrases: WakePhraseSet, tuning: WakeTuning) async throws {}
    func feed(_ samples: [Float]) async -> WakeEvent? { nil }
    func reset() async {}
    func stats() async -> WakeStats { WakeStats() }
    func spell(_ samples: [Float]) async -> String? {
        defer { next.append(next.removeFirst()) }
        return next[0]
    }
}
#endif
