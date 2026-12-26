#if os(iOS)
import Accelerate
import AudioEngineGuard
import AVFAudio
import CallKit
import UIKit

/// Holds the microphone for Standby (docs/voice/STANDBY.md, sections 3 to 5). An input tap and nothing else: the mixer
/// and the output node are never touched, so his other audio keeps its own path. Session and engine calls run on the
/// driver's queue. This class keeps the base hold and brings the system's notifications to the main actor, in order.
@MainActor
final class StandbyEngine: StandbyAudio {
    var onEvent: ((StandbyAudioEvent) -> Void)?
    var onFault: ((StandbyFault, StandbyFault.Site) -> Void)?

    private let foreground = StandbyForeground()
    private let driver: StandbyDriver
    private var intake: StandbyIntake?
    private var calls: StandbyCalls?
    private var observers: [NSObjectProtocol] = []
    /// Counts armings and disarmings, so that the end of an old one cannot touch the next.
    private var turn = 0

    init() {
        driver = StandbyDriver(foreground)
        driver.onEvent = { [weak self] event in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onEvent?(event) } }
        }
        driver.onFault = { [weak self] fault, site in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onFault?(fault, site) } }
        }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    var readings: StandbyReadings {
        let session = AVAudioSession.sharedInstance(), route = session.currentRoute, heard = intake?.meter ?? StandbyMeter()
        return StandbyReadings(buffers: heard.buffers, zeroBuffers: heard.zeroBuffers,
                               out: route.outputs.first.map { StandbyPort($0.portType) }, input: route.inputs.first.map { StandbyPort($0.portType, input: true) },
                               rate: Int(session.sampleRate), otherAudio: session.isOtherAudioPlaying)
    }

    func arm(_ recipe: StandbyRecipe, samples: @escaping @Sendable ([Float]) -> Void) async -> StandbyFault? {
        watch()
        turn += 1
        let mine = turn
        // SwiftUI's scene phase can be a moment ahead of the application's own state.
        for _ in 0..<10 where UIApplication.shared.applicationState != .active { try? await Task.sleep(for: .milliseconds(100)) }
        foreground.isActive = UIApplication.shared.applicationState == .active
        guard mine == turn else { return .notActive }  // let go of while it waited
        var fault: StandbyFault? = .notActive
        if foreground.isActive {
            InlineAudio.shared.beginBaseHold()
            let intake = StandbyIntake(samples)
            self.intake = intake
            fault = await driver.arm(recipe, intake)
        }
        if fault != nil, mine == turn { disarm() }
        return fault
    }

    func resume(_ plan: StandbyResumePlan, more: Bool) async -> StandbyTry { await driver.resume(plan, more: more) }
    func restart() async -> StandbyFault? { await driver.restart() }
    #if DEBUG
    func isRunning() async -> Bool { await driver.isRunning() }
    #endif
    func checkRoute() { driver.checkRoute() }
    func halt() { driver.halt() }

    /// The session first, then the hold: a clip that is still playing takes the session only when it is free (section 4).
    func disarm() {
        turn += 1
        let mine = turn
        driver.disarm { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.turn == mine else { return }  // armed again since: the hold is the new one's
                    self.intake = nil
                    InlineAudio.shared.endBaseHold()
                }
            }
        }
    }

    // MARK: what iOS says

    func checkCall() { calls?.look() }

    func watch() {
        guard observers.isEmpty else { return }
        for (name, active) in [(UIApplication.didBecomeActiveNotification, true), (UIApplication.willResignActiveNotification, false)] {
            // No queue: it is told while UIKit is still announcing it, before anything else can run.
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [foreground] _ in
                foreground.isActive = active
            })
        }
        observe(AVAudioSession.routeChangeNotification) { _ in .routeChanged }
        observe(AVAudioSession.mediaServicesWereResetNotification) { _ in .mediaReset }
        // iOS 27 replaces this one by the two below and still sends it. The center takes the first of a pair.
        observe(AVAudioSession.interruptionNotification) { note in StandbyNotice(old: note.userInfo ?? [:]).map(StandbyAudioEvent.interruption) }
        if #available(iOS 27.0, *) {
            observe(AVAudioSession.didBecomeInactiveNotification) { note in
                let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                let source: StandbyNotice.Source
                switch context?.source {
                case .app: source = .app
                case .system: source = .system
                default: source = .other
                }
                return .interruption(StandbyNotice(kind: .inactive, reason: context?.interruptionContext.map { .init($0.reason.rawValue) }, source: source))
            }
            // Whatever it recommends: a mixable session may resume without the hint (P4).
            observe(AVAudioSession.resumptionRecommendationNotification) { note in
                let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                let advice: StandbyNotice.Advice
                switch context?.recommendation {
                case .shouldResume: advice = .resume
                case .shouldNotResume: advice = .wait
                default: advice = .other
                }
                return .interruption(StandbyNotice(kind: .recommendation, advice: advice))
            }
        }
        calls = StandbyCalls { [weak self] active in self?.onEvent?(active ? .callBegan : .callEnded) }
    }

    private func observe(_ name: Notification.Name, _ read: @escaping @Sendable (Notification) -> StandbyAudioEvent?) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            guard let event = read(note) else { return }
            MainActor.assumeIsolated { self?.onEvent?(event) }
        })
    }
}

/// Phone calls and calls of apps that use CallKit, from the first ring. Needs no permission.
@MainActor
private final class StandbyCalls: NSObject, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    private let changed: (Bool) -> Void
    private var active = false

    init(_ changed: @escaping (Bool) -> Void) {
        self.changed = changed
        super.init()
        observer.setDelegate(self, queue: .main)
        look()
    }

    nonisolated func callObserver(_ observer: CXCallObserver, callChanged call: CXCall) { MainActor.assumeIsolated { look() } }

    /// Also when Standby asks: iOS may leave out the end of a call while it keeps the app suspended.
    func look() {
        let now = observer.calls.contains { !$0.hasEnded }
        guard now != active else { return }
        active = now
        changed(now)
    }
}

/// Whether the app is active at this moment, for the driver's queue (P1, P2).
private final class StandbyForeground: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isActive: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Takes the tap's buffers off the audio thread, turns them into 16 kHz mono and hands them on, in order. It counts what
/// it could hand on, so a converter that fails shows as a stall.
private final class StandbyIntake: @unchecked Sendable {
    private static let mono16k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(StandbyRing.rate), channels: 1, interleaved: false)

    private let queue = DispatchQueue(label: "hm.standby.samples", qos: .userInitiated)
    private let samples: @Sendable ([Float]) -> Void
    private let lock = NSLock()
    private var counts = StandbyMeter()
    private var run = 0
    private var first: DispatchSemaphore?
    /// Used on `queue` only, like everything in `convert`.
    private var converter: AVAudioConverter?
    #if DEBUG && targetEnvironment(simulator)
    private lazy var file = StandbyWav(path: StandbyProbe.wav)
    #endif

    init(_ samples: @escaping @Sendable ([Float]) -> Void) { self.samples = samples }

    var meter: StandbyMeter { lock.withLock { counts } }

    /// A new engine is about to deliver. Buffers an old one still had under way are dropped from here on. The semaphore
    /// tells when the first buffer of the new one arrived.
    func begin() -> (run: Int, first: DispatchSemaphore) {
        let first = DispatchSemaphore(value: 0)
        return lock.withLock {
            run += 1
            self.first = first
            counts.started(at: ProcessInfo.processInfo.systemUptime)
            return (run, first)
        }
    }

    /// On the audio thread: copy and leave.
    func take(_ buffer: AVAudioPCMBuffer, run: Int) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let count = Int(buffer.frameLength), rate = buffer.format.sampleRate
        var mono = [Float](UnsafeBufferPointer(start: channels[0], count: count))
        let width = Int(buffer.format.channelCount)
        if width > 1 {
            for channel in 1..<width { vDSP.add(mono, UnsafeBufferPointer(start: channels[channel], count: count), result: &mono) }
            vDSP.divide(mono, Float(width), result: &mono)
        }
        queue.async { self.convert(mono, rate, run) }
    }

    private func convert(_ mono: [Float], _ rate: Double, _ run: Int) {
        guard lock.withLock({ run == self.run }), let out = resample(mono, rate) else { return }
        let silent = vDSP.maximumMagnitude(out) == 0
        let first = lock.withLock { () -> DispatchSemaphore? in
            defer { self.first = nil }
            counts.took(seconds: Double(mono.count) / rate, silent: silent, at: ProcessInfo.processInfo.systemUptime)
            return self.first
        }
        samples(out)
        first?.signal()
    }

    private func resample(_ mono: [Float], _ rate: Double) -> [Float]? {
        #if DEBUG && targetEnvironment(simulator)
        if file != nil { return file?.next(seconds: Double(mono.count) / rate) }
        #endif
        guard let target = Self.mono16k else { return nil }
        if converter?.inputFormat.sampleRate != rate {
            converter = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1).flatMap { AVAudioConverter(from: $0, to: target) }
        }
        guard let converter, let source = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(mono.count)),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(mono.count) * target.sampleRate / rate) + 64),
              let input = source.floatChannelData?[0], let samples = output.floatChannelData?[0] else { return nil }
        source.frameLength = AVAudioFrameCount(mono.count)
        _ = UnsafeMutableBufferPointer(start: input, count: mono.count).update(from: mono)
        var given = false
        let result = converter.convert(to: output, error: nil) { _, state in
            state.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : source
        }
        guard result != .error else { self.converter = nil; return nil }
        return [Float](UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
    }
}

/// Every session and engine call of Standby, in order, on one queue. Its state belongs to that queue.
private final class StandbyDriver: @unchecked Sendable {
    /// Set once, before the first call.
    var onEvent: @Sendable (StandbyAudioEvent) -> Void = { _ in }
    var onFault: @Sendable (StandbyFault, StandbyFault.Site) -> Void = { _, _ in }

    private let queue = DispatchQueue(label: "hm.standby.audio", qos: .userInitiated)
    /// Not kept: with Standby off nothing here touches the session.
    private var session: AVAudioSession { .sharedInstance() }
    private let foreground: StandbyForeground
    private var recipe: StandbyRecipe?
    private var intake: StandbyIntake?
    private var engine: AVAudioEngine?
    private var stallWatch: DispatchSourceTimer?
    private var configuration: NSObjectProtocol?
    private var activated = false, refusesAlerts = false
    /// The input iOS stayed with when asked for another one. Asking again would only repeat the refusal.
    private var refused: String?

    init(_ foreground: StandbyForeground) { self.foreground = foreground }

    func arm(_ recipe: StandbyRecipe, _ intake: StandbyIntake) async -> StandbyFault? { await run { $0.armNow(recipe, intake) } }
    func resume(_ plan: StandbyResumePlan, more: Bool) async -> StandbyTry { await run { $0.resumeNow(plan, more) } }
    func restart() async -> StandbyFault? { await run { $0.told($0.start(), .engine) } }
    func checkRoute() { queue.async { self.checkRouteNow() } }
    func halt() { queue.async { self.stop() } }
    func disarm(_ done: @escaping @Sendable () -> Void) { queue.async { self.disarmNow(); done() } }

    private func run<T: Sendable>(_ work: @escaping @Sendable (StandbyDriver) -> T) async -> T {
        await withCheckedContinuation { done in queue.async { done.resume(returning: work(self)) } }
    }
    #if DEBUG
    func isRunning() async -> Bool { await run { $0.engine?.isRunning == true } }
    #endif

    // MARK: the session

    private func armNow(_ recipe: StandbyRecipe, _ intake: StandbyIntake) -> StandbyFault? {
        stop()
        (self.recipe, self.intake, refused) = (recipe, intake, nil)
        let same = session.category == recipe.sessionCategory && session.mode == recipe.sessionMode && session.categoryOptions == recipe.sessionOptions
        for call in StandbySessionPlan.arm(categoryDiffers: !same) {
            // P1, P2: looked at right before each of these two calls, because he can leave the app between them.
            if call.needsForeground, !foreground.isActive { return .notActive }
            do { try perform(call, recipe) } catch {
                let fault = failed(error, .arm)
                if call.isRequired { return fault }
            }
        }
        // He is in the app and nothing is lost by waiting, but a failure here costs him another visit. So a busy phone
        // gets time, and a second engine.
        return told(start(patience: 4), .engine) == nil ? nil : told(start(patience: 4), .engine)
    }

    /// Called by `armNow` only, behind its guard.
    private func perform(_ call: StandbySessionPlan.Call, _ recipe: StandbyRecipe) throws {
        switch call {
        case .setCategory: try session.setCategory(recipe.sessionCategory, mode: recipe.sessionMode, options: recipe.sessionOptions)
        case .allowHaptics: try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        case .refuseAlerts:
            try session.setPrefersNoInterruptionsFromSystemAlerts(true)
            refusesAlerts = true
        case .preferMicrophone:
            guard let wanted = microphone(for: recipe), session.preferredInput?.uid != wanted.uid else { return }
            try session.setPreferredInput(wanted)
        case .activate:
            try session.setActive(true)
            activated = true
        }
    }

    /// P4: the plan's calls. This is the one activation that may run while the app is not active. Never `setCategory`: without
    /// its category the session is lost until he opens the app.
    private func resumeNow(_ plan: StandbyResumePlan, _ more: Bool) -> StandbyTry {
        guard let recipe, session.category == recipe.sessionCategory, session.categoryOptions.contains(.mixWithOthers) else {
            return StandbyTry(hopeless: .categoryLost)
        }
        var active = false
        return plan.run(more: more, now: { Int(ProcessInfo.processInfo.systemUptime * 1_000) }) { call in
            do {
                switch call {
                case .activate:
                    try session.setActive(true)
                    (active, activated) = (true, true)
                case .start: return start(patience: active ? 3 : 1.5)
                case .deactivate: try session.setActive(false)
                }
                return nil
            } catch { return StandbyFault(error) }
        }
    }

    /// Only a session this driver activated is given back: voice mode's own is not touched.
    private func disarmNow() {
        stop()
        if activated {
            do { try session.setActive(false, options: .notifyOthersOnDeactivation) } catch { _ = failed(error, .engine) }
            try? session.setPreferredInput(nil)
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(false)
        }
        // Also when the arming failed after it: the wish belongs to Standby and not to what uses the session next.
        if refusesAlerts {
            do { try session.setPrefersNoInterruptionsFromSystemAlerts(false) } catch { _ = failed(error, .engine) }
        }
        (recipe, intake, refused, activated, refusesAlerts) = (nil, nil, nil, false, false)
    }

    /// Something was plugged in, connected or taken away: stay on the recipe's microphone.
    private func checkRouteNow() {
        guard let recipe, engine != nil, let now = session.currentRoute.inputs.first, let wanted = microphone(for: recipe) else { return }
        guard now.uid != wanted.uid else { refused = nil; return }
        guard now.uid != refused else { return }
        refused = now.uid
        do { try session.setPreferredInput(wanted) } catch { _ = failed(error, .engine) }
    }

    private func microphone(for recipe: StandbyRecipe) -> AVAudioSessionPortDescription? {
        switch recipe.microphone {
        case .builtIn: return session.availableInputs?.first { $0.portType == .builtInMic }
        }
    }

    // MARK: the engine

    /// A new engine on the session as it is. It has started when the microphone delivered its first buffer, which took
    /// 0.1 to 0.3 s on his phone. `patience`: how many seconds that may take. It tells nobody of a fault.
    private func start(patience: Double = 1.5) -> StandbyFault? {
        stop()
        guard let intake else { return .noInput }
        let engine = AVAudioEngine(), (run, first) = intake.begin()
        #if DEBUG && targetEnvironment(simulator)
        Task { @MainActor in HMStandbyJoinedProbe.log("input", ["run": run]) }
        #endif
        do { try AudioEngineGuard.startInput(of: engine, tapSeconds: 0.1) { buffer, _ in intake.take(buffer, run: run) } }
        catch { return StandbyFault(error) }
        self.engine = engine
        guard first.wait(timeout: .now() + patience) == .success else {
            stop()
            return .noBuffers
        }
        watch(engine, intake)
        return nil
    }

    private func watch(_ engine: AVAudioEngine, _ intake: StandbyIntake) {
        configuration = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self, weak engine] _ in
            // Not in here: it is posted from inside the engine.
            self?.queue.async {
                guard let self, let engine, engine === self.engine, !engine.isRunning else { return }
                self.onEvent(.engineStopped)
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [onEvent] in
            if intake.meter.stalled(at: ProcessInfo.processInfo.systemUptime) { onEvent(.stalled) }
        }
        timer.resume()
        stallWatch = timer
    }

    private func stop() {
        stallWatch?.cancel()
        if let configuration { NotificationCenter.default.removeObserver(configuration) }
        if let engine { AudioEngineGuard.stopInput(of: engine) }
        (stallWatch, configuration, engine) = (nil, nil, nil)
    }

    private func failed(_ error: Error, _ site: StandbyFault.Site) -> StandbyFault {
        let fault = StandbyFault(error)
        onFault(fault, site)
        return fault
    }

    private func told(_ fault: StandbyFault?, _ site: StandbyFault.Site) -> StandbyFault? { fault.map { failed($0, site) } }
}

private extension StandbyRecipe {
    var sessionCategory: AVAudioSession.Category { switch category { case .playAndRecord: .playAndRecord } }
    var sessionMode: AVAudioSession.Mode { switch mode { case .standard: .default } }
    var sessionOptions: AVAudioSession.CategoryOptions {
        options.reduce(into: []) { out, option in
            switch option {
            case .mixWithOthers: out.insert(.mixWithOthers)
            case .defaultToSpeaker: out.insert(.defaultToSpeaker)
            case .allowBluetoothA2DP: out.insert(.allowBluetoothA2DP)
            }
        }
    }
}

private extension StandbyPort {
    init(_ port: AVAudioSession.Port, input: Bool = false) {
        switch port {
        case .builtInSpeaker: self = .speaker
        case .builtInReceiver: self = .receiver
        case .headphones: self = .headphones
        case .bluetoothA2DP: self = .btA2DP
        case .bluetoothHFP: self = input ? .micBluetooth : .btHFP
        case .bluetoothLE: self = input ? .micBluetooth : .btLE
        case .airPlay: self = .airplay
        case .carAudio: self = .carplay
        case .usbAudio: self = .usb
        case .HDMI: self = .hdmi
        case .lineIn, .lineOut: self = .line
        case .builtInMic: self = .micBuiltIn
        case .headsetMic: self = .micHeadset
        default: self = .other
        }
    }
}

private extension StandbyNotice {
    /// The notification iOS has always sent. Nil for one of a type this build does not know.
    init?(old info: [AnyHashable: Any]) {
        func number(_ key: String) -> UInt? { (info[key] as? NSNumber)?.uintValue }
        switch number(AVAudioSessionInterruptionTypeKey).flatMap(AVAudioSession.InterruptionType.init) {
        case .began:
            // By its text, because the SDK has retired the name. iOS says a suspension with it or with the reason.
            let suspended = (info["AVAudioSessionInterruptionWasSuspendedKey"] as? NSNumber)?.boolValue
            self.init(kind: .began, reason: number(AVAudioSessionInterruptionReasonKey).map { .init($0) }, wasSuspended: suspended)
        case .ended:
            self.init(kind: .ended, shouldResume: number(AVAudioSessionInterruptionOptionKey).map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) })
        default: return nil
        }
    }
}

private extension StandbySituation {
    @MainActor static var now: Self {
        let app = UIApplication.shared, state: App
        switch app.applicationState {
        case .active: state = .active
        case .background: state = .background
        default: state = .inactive
        }
        return Self(app: state, otherAudio: AVAudioSession.sharedInstance().isOtherAudioPlaying, secondsLeft: app.backgroundTimeRemaining)
    }
}
#endif

#if os(iOS) && canImport(FluidAudio)
import UserNotifications

// MARK: Standby in the app

extension StandbyCenter {
    /// The real one, for `AppModel`.
    static func app(for app: AppModel) -> StandbyCenter {
        #if DEBUG
        if StandbyProbe.isOn { return StandbyProbe.center() }
        #endif
        let settings = StandbySettings(), allowance = StandbyAllowance.app(), notices = StandbyNotices()
        var deps = StandbyDependencies(
            audio: StandbyEngine(), settings: settings, clock: SystemVoiceClock(),
            reporter: StandbyReporter(post: {
                let api = API.shared
                guard VoiceDiagnostics.sharing, !DemoMode.isOn, api.isSignedIn else { return nil }
                return { try await api.postStandbyRows($0) }
            }),
            makeDetector: { FluidWakeDetector() },
            checks: StandbyChecks(
                signedIn: { API.shared.isSignedIn && !DemoMode.isOn },
                // Whether the wake model can spell it is only known with the model there.
                phraseUsable: { WakePhraseCheck.problem(settings.phrase) == nil && (try? FluidWakeDetector.phraseProblem(settings.phrase)) == nil },
                microphoneAllowed: { AVAudioApplication.shared.recordPermission == .granted },
                voiceModelsInstalled: { VoiceModelStore.isInstalled() }, wakeModelsInstalled: { FluidWakeDetector.isInstalled() },
                consentGiven: { [weak app] in await app?.standbyConsent(StandbyTarget(settings.chat)) }),
            capabilities: { try? await API.shared.capabilities() },
            tuning: { try await API.shared.standbyConfig() },
            converse: { [weak app] in await app?.converse(after: $0) })
        deps.stopBorrowers = { [weak app] in app?.voiceCenter.standbyLetsGo() }
        deps.notice = { notices.paused($0) }
        deps.alarm = { notices.perform($0) }
        deps.stayAwake = { allowance.keep($0) }
        deps.island = { StandbyActivityCards.runner.take($0) }
        deps.vitals = { .now }
        deps.situation = { .now }
        #if DEBUG && targetEnvironment(simulator)
        if HMStandbyJoinedProbe.isOn { deps.beatEvery = 10 }
        #endif
        let center = StandbyCenter(deps)
        InlineAudio.shared.onVoice = { [weak center] in center?.borrowersChanged($0) }
        #if DEBUG && targetEnvironment(simulator)
        HMStandbyJoinedProbe.begin(center, deps.reporter)
        #endif
        return center
    }
}

extension AppModel {
    /// What a wake starts: one hands-free conversation in the Standby target chat (docs/voice/app.md). Standby listens
    /// again when it is over.
    func converse(after wake: WakeEvent) async {
        #if DEBUG
        NSLog("HMStandby wake look=%d ms=%d score=%.2f", wake.look, wake.lookMs, wake.score)
        #endif
        #if DEBUG && targetEnvironment(simulator)
        HMStandbyJoinedProbe.log("wake", ["phrase_end": wake.phraseEnd, "look": wake.look, "look_ms": wake.lookMs,
                                          "variant": wake.variant, "score": Double(wake.score)])
        #endif
        let result = await voiceCenter.runStandbyConversation(
            StandbyConversationRequest(audio: standby.audio(after: wake), earcon: StandbySettings().earcon))
        #if DEBUG && targetEnvironment(simulator)
        HMStandbyJoinedProbe.log("conversation", ["why": result.why.rawValue, "turns": result.turns, "sent": result.sent, "seconds": result.seconds,
                                                  "echo_ms": HMStandbyEcho.shared?.heardMs ?? 0])
        #endif
        standby.conversationEnded(StandbyConversationEnd(result))
    }

    /// He allowed everyone who would receive what he says to Standby: the pinned chat's providers, or those of the bot a
    /// new chat starts with. Nil while the Mac has not said which bots it has. A conversation checks its own chat again.
    fileprivate func standbyConsent(_ target: StandbyTarget) async -> Bool? {
        if !botsLoaded { await refreshBots() }
        guard botsLoaded else { return nil }
        let recipients: [AIRecipient]
        if let session = target.session, let chat = openChats.map(\.1).first(where: { $0.profile == target.profile && $0.sessionId == session }) {
            recipients = chat.aiRecipients
        } else {
            guard let bot = target.profile.flatMap(bot) ?? bot("default") ?? bots.first else { return nil }
            let catalog = catalogScope(bot.id).flatMap { catalogStore.state($0).catalog }
            recipients = AIConsent.recipients(primary: bot.provider, fallbacks: bot.fallbacks?.map(\.provider) ?? [], catalog: catalog)
        }
        return AIConsent.shared.missing(recipients, sample: false).isEmpty
    }
}

extension StandbyAllowance {
    static func app() -> StandbyAllowance {
        StandbyAllowance(begin: { expired in
            let task = UIApplication.shared.beginBackgroundTask(withName: "Standby") { MainActor.assumeIsolated { expired() } }
            return task == .invalid ? nil : task.rawValue
        }, end: { UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: $0)) })
    }
}

/// Standby's two notifications: "paused", and the alarm that speaks when Standby no longer can. Only if he already lets the
/// app notify him: Standby never asks for that. A tap opens the app, as with any notification that names no chat.
@MainActor
private final class StandbyNotices {
    private static let paused = "hm.standby.paused", stopped = "hm.standby.stopped"
    private var last: Task<Void, Never>?
    private var center: UNUserNotificationCenter { .current() }

    func paused(_ on: Bool) {
        inOrder { on ? await self.add(Self.paused, after: nil) : self.remove(Self.paused) }
    }

    func perform(_ alarm: StandbyAlarm) {
        inOrder {
            switch alarm {
            case .set(let seconds): await self.add(Self.stopped, after: seconds)
            case .ring:
                self.center.removePendingNotificationRequests(withIdentifiers: [Self.stopped])
                await self.add(Self.stopped, after: nil)
            case .clear: self.center.removeDeliveredNotifications(withIdentifiers: [Self.stopped])
            case .off: self.remove(Self.stopped)
            }
        }
    }

    /// Adding one takes a moment. What takes it back must not overtake it.
    private func inOrder(_ work: @escaping @MainActor () async -> Void) {
        last = Task { [last] in
            await last?.value
            await work()
        }
    }

    /// In place of the one with the same `id` that is still to come.
    private func add(_ id: String, after seconds: Double?) async {
        guard [.authorized, .provisional, .ephemeral].contains(await center.notificationSettings().authorizationStatus) else { return }
        let content = UNMutableNotificationContent()
        content.title = "Wake phrase stopped listening"  // the same words for both: he can do the same about both
        content.body = "Open Prometheus to turn it back on."
        let trigger = seconds.map { UNTimeIntervalNotificationTrigger(timeInterval: $0, repeats: false) }
        try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
    }

    private func remove(_ id: String) {
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }
}

private extension StandbyVitals {
    @MainActor static var now: Self {
        let device = UIDevice.current, info = ProcessInfo.processInfo
        device.isBatteryMonitoringEnabled = true  // the level is unknown without it
        let thermal: StandbyBeat.Thermal
        switch info.thermalState {
        case .nominal: thermal = .nominal
        case .fair: thermal = .fair
        case .serious: thermal = .serious
        case .critical: thermal = .critical
        @unknown default: thermal = .critical
        }
        return Self(battery: device.batteryLevel < 0 ? nil : Int((device.batteryLevel * 100).rounded()),
                    charging: device.batteryState == .unknown ? nil : device.batteryState != .unplugged,
                    thermal: thermal, lowPower: info.isLowPowerModeEnabled, memoryMB: memoryInUse)
    }

    /// What iOS counts against the app's memory limit.
    private static var memoryInUse: Int? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint >> 20) : nil
    }
}
#endif

#if DEBUG && os(iOS) && canImport(FluidAudio)
import CryptoKit

// MARK: the probe

/// What Tests/StandbyProbe.py asks for at launch (docs/voice/STANDBY.md, section 12). `-HMStandbyArm 1` turns Standby on
/// for this launch, with no Mac and no setting. The other flags change it only then:
/// `-HMStandbyScriptWake <s>` wakes when that second of audio is fed, in place of the wake models;
/// `-HMStandbyInterruptAt <s>` takes the microphone away for 2 s, through the real notification;
/// `-HMStandbyInterruptFor <s>` for longer than that;
/// `-HMStandbyBeat <s>` sets the seconds between heartbeats;
/// `HMStandbyWav=<path>` in the environment (simulator only) is heard in place of the microphone.
/// Every line it writes is `HMStandby {json}`.
@MainActor
enum StandbyProbe {
    static var isOn: Bool { UserDefaults.standard.bool(forKey: "HMStandbyArm") }
    nonisolated static var wav: String? { ProcessInfo.processInfo.environment["HMStandbyWav"] }

    private static func seconds(_ name: String) -> Double? {
        let value = UserDefaults.standard.double(forKey: name)
        return value > 0 ? value : nil
    }

    static func log(_ event: String, _ fields: [String: Any] = [:]) {
        var line = fields
        (line["e"], line["t"]) = (event, Int(Date().timeIntervalSince1970 * 1_000))
        line["app"] = UIApplication.shared.applicationState == .background ? "background" : "open"
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        // Not NSLog, which cuts a long line.
        FileHandle.standardError.write(Data("HMStandby ".utf8) + data + Data("\n".utf8))
    }

    /// The real center and engine. Only what needs a Mac is replaced.
    static func center() -> StandbyCenter {
        let settings = StandbySettings(defaults: UserDefaults(suiteName: "hm.standby.probe") ?? .standard)
        settings.enabled = true
        let allowance = StandbyAllowance.app(), script = seconds("HMStandbyScriptWake")
        let reporter = StandbyReporter(post: { { _ in } })
        reporter.onBatch = { log("batch", ["body": $0]) }
        weak var center: StandbyCenter?
        var deps = StandbyDependencies(
            audio: StandbyEngine(), settings: settings, clock: SystemVoiceClock(), reporter: reporter,
            makeDetector: {
                guard let script else { return FluidWakeDetector() }
                let end = Int64(script * Double(StandbyRing.rate))
                return ScriptedWakeDetector(events: [WakeEvent(score: -0.1, phraseEnd: end, variant: 0, look: 1, lookMs: 0)])
            },
            checks: StandbyChecks(microphoneAllowed: { AVAudioApplication.shared.recordPermission == .granted },
                                  wakeModelsInstalled: { script != nil || FluidWakeDetector.isInstalled() }),
            capabilities: { BridgeCapabilities(features: ["standby_v1", "standby_diagnostics_v1", "standby_diagnostics_v2"], deviceID: "probe", manageDevices: false) },
            tuning: { throw APIError.notSignedIn },
            converse: { wake in if let center { await converse(wake, center) } })
        deps.stayAwake = { allowance.keep($0) }
        deps.island = { StandbyActivityCards.runner.take($0) }
        deps.vitals = { .now }
        deps.situation = { .now }
        deps.beatEvery = seconds("HMStandbyBeat")
        let made = StandbyCenter(deps)
        center = made
        log("state", ["s": made.state.name])
        made.onTransition = { state in
            var fields = ["s": state.name]
            if case .paused(let why) = state { fields["why"] = why.rawValue }
            if case .failed(let why) = state { fields["why"] = why.rawValue }
            log("state", fields)
            if state == .listening { interruptOnce() }
        }
        InlineAudio.shared.onVoice = { [weak made] in made?.borrowersChanged($0) }
        return made
    }

    /// Reads what a conversation would hear, 2.0 s from the phrase on, and prints a sum the probe can make from the file.
    private static func converse(_ wake: WakeEvent, _ center: StandbyCenter) async {
        log("wake", ["phrase_end": wake.phraseEnd, "look": wake.look])
        let wanted = 2 * StandbyRing.rate
        var heard: [Float] = []
        for await piece in center.audio(after: wake) {
            heard += piece
            if heard.count >= wanted { break }
        }
        var bytes = Data()
        for sample in heard.prefix(wanted) {
            withUnsafeBytes(of: Int16(clamping: Int((sample * 32_768).rounded())).littleEndian) { bytes.append(contentsOf: $0) }
        }
        let sum = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        log("audio", ["from": wake.phraseEnd - Int64(WakeTuning.standard.leadMs * StandbyRing.rate / 1_000), "count": bytes.count / 2, "sha256": sum])
        center.conversationEnded(StandbyConversationEnd(why: .noSpeech))
    }

    private static var interrupted = false

    private static func interruptOnce() {
        guard !interrupted, let after = seconds("HMStandbyInterruptAt") else { return }
        interrupted = true
        let length = seconds("HMStandbyInterruptFor") ?? 2
        Task {
            for (wait, type, key) in [(after, AVAudioSession.InterruptionType.began, AVAudioSessionInterruptionReasonKey), (length, .ended, AVAudioSessionInterruptionOptionKey)] {
                try? await Task.sleep(for: .seconds(wait))
                NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
                                                userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue, key: type == .ended ? 1 : 0])
            }
        }
    }
}
#endif

#if DEBUG && targetEnvironment(simulator) && os(iOS) && canImport(FluidAudio)
// MARK: the joined probe

/// `-HMStandbyJoined 1`: the app's own Standby, signed in to the Mac that `HMServer` names, from the real detector to the
/// spoken reply (Tests/StandbyProbe.py, case `joined`). Only the microphone is replaced, by `HMStandbyWav`.
/// It starts as he does in the settings: five takes of the phrase (`HMStandbyTakes`, a folder) become its spellings, then
/// the switch goes on. Every line has `at`, the samples this arming has heard, and none has a word of what was said.
@MainActor
enum HMStandbyJoinedProbe {
    nonisolated static var isOn: Bool { UserDefaults.standard.bool(forKey: "HMStandbyJoined") }
    private static weak var center: StandbyCenter?

    static func log(_ event: String, _ fields: [String: Any] = [:]) {
        guard isOn else { return }
        StandbyProbe.log(event, fields.merging(["at": center?.heardSamples ?? 0]) { $1 })
    }

    static func begin(_ center: StandbyCenter, _ reporter: StandbyReporter) {
        guard isOn else { return }
        self.center = center
        reporter.onBatch = { log("batch", ["body": $0]) }
        center.onTransition = { state in
            var fields = ["s": state.name]
            if case .paused(let why) = state { fields["why"] = why.rawValue }
            if case .failed(let why) = state { fields["why"] = why.rawValue }
            log("state", fields)
        }
        HMStandbySessionWatch.start { call in Task { @MainActor in log("session", ["call": call]) } }
        // With no takes this is a later launch: what he set stands, and Standby arms by itself or it does not.
        guard let takes = ProcessInfo.processInfo.environment["HMStandbyTakes"] else { return }
        let settings = StandbySettings()
        (settings.enabled, settings.phrase, settings.variants) = (false, StandbySettings.defaultPhrase, [])
        Task {
            await teach(settings, from: URL(fileURLWithPath: takes))
            center.setEnabled(true)
        }
    }

    /// What the teaching screen does with his takes. The detector that hears them is not the one that listens later.
    private static func teach(_ settings: StandbySettings, from folder: URL) async {
        let detector = FluidWakeDetector()
        var heard: [String] = []
        for number in 1...5 {
            guard let take = StandbyWav(path: folder.appendingPathComponent("take\(number).wav").path) else { continue }
            if let spelling = await detector.spell(take.samples) { heard.append(spelling) }
        }
        settings.variants = WakeEnrollment.variants(phrase: settings.phrase, heard: heard)
        log("taught", ["usable": heard.count, "spellings": settings.variants.count])
    }

    /// The states of a voice session by name. What it heard or says is in some of them and stays out.
    static func follow(_ mode: VoiceMode) {
        guard isOn else { return }
        var last = ""
        mode.onTransition = { state in
            let name = String(String(describing: state).prefix { $0 != "(" })
            if name != last { log("voice", ["s": name]) }
            last = name
        }
    }
}

/// Tells of every call that changes the audio session, whoever makes it (docs/voice/STANDBY.md, P1 to P3).
private enum HMStandbySessionWatch {
    private typealias Fault = UnsafeMutableRawPointer?

    static func start(_ told: @escaping @Sendable (String) -> Void) {
        func watch(_ name: String, _ replacement: (IMP, Selector) -> AnyObject) {
            let selector = NSSelectorFromString(name)
            guard let method = class_getInstanceMethod(object_getClass(AVAudioSession.sharedInstance()), selector) else { return told("not watched: " + name) }
            method_setImplementation(method, imp_implementationWithBlock(replacement(method_getImplementation(method), selector)))
        }
        watch("setCategory:mode:options:error:") { old, name in
            typealias Call = @convention(c) (AVAudioSession, Selector, NSString, NSString, UInt, Fault) -> Bool
            let block: @convention(block) (AVAudioSession, NSString, NSString, UInt, Fault) -> Bool = {
                told("setCategory"); return unsafeBitCast(old, to: Call.self)($0, name, $1, $2, $3, $4)
            }
            return unsafeBitCast(block, to: AnyObject.self)
        }
        watch("setActive:withOptions:error:") { old, name in
            typealias Call = @convention(c) (AVAudioSession, Selector, Bool, UInt, Fault) -> Bool
            let block: @convention(block) (AVAudioSession, Bool, UInt, Fault) -> Bool = {
                told($1 ? "activate" : "deactivate"); return unsafeBitCast(old, to: Call.self)($0, name, $1, $2, $3)
            }
            return unsafeBitCast(block, to: AnyObject.self)
        }
        watch("setPreferredInput:error:") { old, name in
            typealias Call = @convention(c) (AVAudioSession, Selector, AVAudioSessionPortDescription?, Fault) -> Bool
            let block: @convention(block) (AVAudioSession, AVAudioSessionPortDescription?, Fault) -> Bool = {
                told("setPreferredInput"); return unsafeBitCast(old, to: Call.self)($0, name, $1, $2)
            }
            return unsafeBitCast(block, to: AnyObject.self)
        }
        watch("overrideOutputAudioPort:error:") { old, name in
            typealias Call = @convention(c) (AVAudioSession, Selector, UInt, Fault) -> Bool
            let block: @convention(block) (AVAudioSession, UInt, Fault) -> Bool = {
                told("overrideOutput"); return unsafeBitCast(old, to: Call.self)($0, name, $1, $2)
            }
            return unsafeBitCast(block, to: AnyObject.self)
        }
        watch("setPreferredIOBufferDuration:error:") { old, name in
            typealias Call = @convention(c) (AVAudioSession, Selector, Double, Fault) -> Bool
            let block: @convention(block) (AVAudioSession, Double, Fault) -> Bool = {
                told("setPreferredIOBufferDuration"); return unsafeBitCast(old, to: Call.self)($0, name, $1, $2)
            }
            return unsafeBitCast(block, to: AnyObject.self)
        }
        watch("setPrefersNoInterruptionsFromSystemAlerts:error:") { old, name in
            typealias Call = @convention(c) (AVAudioSession, Selector, Bool, Fault) -> Bool
            let block: @convention(block) (AVAudioSession, Bool, Fault) -> Bool = {
                told($1 ? "refuseAlerts" : "allowAlerts"); return unsafeBitCast(old, to: Call.self)($0, name, $1, $2)
            }
            return unsafeBitCast(block, to: AnyObject.self)
        }
        watch("setAllowHapticsAndSystemSoundsDuringRecording:error:") { old, name in
            typealias Call = @convention(c) (AVAudioSession, Selector, Bool, Fault) -> Bool
            let block: @convention(block) (AVAudioSession, Bool, Fault) -> Bool = {
                told("allowHaptics"); return unsafeBitCast(old, to: Call.self)($0, name, $1, $2)
            }
            return unsafeBitCast(block, to: AnyObject.self)
        }
    }
}

/// `-HMStandbyEcho <gain>`: what the phone plays is in its own microphone too, as on a loudspeaker. The voice player's
/// mixer hands its sound in; the file microphone adds it to the next thing it hears.
final class HMStandbyEcho: @unchecked Sendable {
    static let shared: HMStandbyEcho? = {
        let gain = UserDefaults.standard.float(forKey: "HMStandbyEcho")
        return gain > 0 ? HMStandbyEcho(gain) : nil
    }()

    private let gain: Float
    private let lock = NSLock()
    private let converter = VoiceCaptureTap(target: VoiceAudioEngine.captureFormat)
    private var waiting: [Float] = []
    private var heard = 0
    /// How much sound of the phone's own the microphone has heard. Silence of the player does not count.
    var heardMs: Int { lock.withLock { heard / (StandbyRing.rate / 1_000) } }

    private init(_ gain: Float) {
        self.gain = gain
        converter.sink = { [weak self] samples in self?.lock.withLock { self?.waiting += samples } }
    }

    func played(_ buffer: AVAudioPCMBuffer) { converter.process(buffer) }

    func added(to file: [Float]) -> [Float] {
        lock.withLock {
            let count = min(file.count, waiting.count)
            guard count > 0 else { return file }
            var out = file
            for index in 0..<count {
                out[index] = max(-1, min(1, out[index] + gain * waiting[index]))
                if abs(waiting[index]) > 0.001 { heard += 1 }
            }
            waiting.removeFirst(count)
            return out
        }
    }
}
#endif

#if DEBUG && targetEnvironment(simulator)
/// A 16 kHz mono file heard in place of the microphone, at the microphone's own pace: for every buffer the microphone
/// delivers, as much of the file as that buffer lasted. After its end it starts over.
private struct StandbyWav {
    let samples: [Float]
    private var heard = 0.0
    private var sent = 0

    init?(path: String?) {
        guard let path, let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
              file.processingFormat.sampleRate == Double(StandbyRing.rate), file.processingFormat.channelCount == 1, file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil, let data = buffer.floatChannelData?[0] else { return nil }
        samples = [Float](UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
    }

    mutating func next(seconds: Double) -> [Float] {
        heard += seconds
        let end = Int(heard * Double(StandbyRing.rate))
        defer { sent = end }
        let file = (sent..<end).map { samples[$0 % samples.count] }
        return HMStandbyEcho.shared?.added(to: file) ?? file
    }
}
#endif