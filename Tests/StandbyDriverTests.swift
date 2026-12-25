import Accelerate
import AVFAudio
import Foundation

/// The driver of App/Sources/Voice/Device/StandbyEngine.swift, its own code, on the Mac. Tests/run-swift.sh puts its text
/// behind this file, so that its private types can be used here. iOS's session and the engine calls are the stand-ins
/// below, which write down what is asked of them. That shows the order of the calls. What iOS answers to them on a phone
/// in his pocket it cannot show. The suite also compiles with build 101, where it lists every scenario that fails.
@main
struct StandbyDriverTests {
    static func main() async {
        await theWayBack()
        #if HM_RESUME_PLAN
        await theOtherWays()
        #endif
        await alertsLeaveTheMicrophoneAlone()
        precondition(problems.isEmpty, "\(problems.count) problems\n  " + problems.joined(separator: "\n  "))
        print("StandbyDriver: ok (the way back with the app's center and driver, and what an arming asks for and takes back)")
    }

    nonisolated(unsafe) static var problems: [String] = []
    static func expect(_ ok: Bool, _ what: @autoclosure () -> String) { if !ok { problems.append(what()) } }

    static let what = 2_003_329_396, held = 561_017_449, refused = 560_557_684

    /// The app's center and driver together, with another app in front: every call from the moment iOS says that it is over, with
    /// the milliseconds it came after that, and when he was told. An engine on a session that is not active fails with
    /// 'what', as on his phone on 2026-12-25.
    @MainActor static func theWayBack() async {
        let ladder = [0, 300, 1_000, 3_000, 10_000, 30_000]
        for (name, activations, starts, calls, told) in [
            ("a clean resume", [0], [0], ["0 activate", "0 start"], []),
            ("something has the microphone, then it is free", [held, held, 0], [0], ["0 activate !pri", "300 activate !pri", "1000 activate", "1000 start"], []),
            ("the activation is refused", [refused], [0], ladder.map { "\($0) activate !int" }, [30_000]),
            ("the start is refused after a good activation", [0], [what], [0, 300, 1_000].flatMap { ["\($0) activate", "\($0) start what"] }, [1_000]),
        ] as [(String, [Int], [Int], [String], [Int])] {
            let rig = await Joined.interrupted()
            (Phone.refusals, Phone.engineFaults) = (activations, starts)
            await rig.ends()
            await rig.pass(seconds: 45)
            let back = rig.center.state == .listening
            expect(Phone.log == calls && rig.told == told && back == told.isEmpty,
                   "\(name): \(Phone.log.joined(separator: ", ")); \(back ? "back" : "not back"), told at \(rig.told)")
        }
    }

    #if HM_RESUME_PLAN
    /// What the tuning can ask for, one try each.
    static func theOtherWays() async {
        let driver = await interrupted()
        Phone.engineFaults = [what]
        let done = await driver.resume(StandbyResumePlan(deactivation: .afterFailedStart), more: true)
        expect(Phone.log == ["activate", "start what", "deactivate"] && done.calls.map(\.fault?.fourCC) == [nil, "what", nil], "\(Phone.log)")
        Phone.log = []
        let old = await driver.resume(StandbyResumePlan(order: .engineFirst), more: true)
        expect(Phone.log == ["start what", "activate", "start what"] && old.calls.count == 3, "build 101's order: \(Phone.log)")
        // Media services were reset and took the category with them. Setting it again is for the foreground only (P2).
        (Phone.log, Phone.session.category) = ([], .soloAmbient)
        let lost = await driver.resume(StandbyResumePlan(), more: true)
        expect(Phone.log.isEmpty && lost.hopeless == .categoryLost, "the category is lost: \(Phone.log)")
    }
    #endif

    /// While armed, a banner call and other alerts do not take the microphone. It is taken back at the end, also of an arming
    /// that failed, and a phone that says no is written down and armed all the same.
    static func alertsLeaveTheMicrophoneAlone() async {
        let faults = Faults()
        func armed(_ refusal: Int = 0) async -> (StandbyDriver, StandbyFault?) {
            Phone.reset()
            faults.all = []
            Phone.refusals = [refusal]
            let foreground = StandbyForeground()
            foreground.isActive = true
            let driver = StandbyDriver(foreground)
            driver.onFault = { fault, site in faults.all.append("\(site) \(fault.code)") }
            return (driver, await driver.arm(.parMix, StandbyIntake { _ in }))
        }
        func disarm(_ driver: StandbyDriver) async { await withCheckedContinuation { done in driver.disarm { done.resume() } } }
        let (driver, fault) = await armed()
        expect(fault == nil && Phone.log == ["category", "haptics true", "alerts refused", "activate", "start"], "an arming asks this of the session, and nothing else: \(Phone.log)")
        Phone.log = []
        await disarm(driver)
        expect(Phone.log == ["deactivate", "haptics false", "alerts allowed"] && faults.all.isEmpty, "a disarming takes it back: \(Phone.log)")
        let (failing, no) = await armed(-50)
        expect(no?.code == -50 && Phone.log.contains("alerts refused"), "an arming that fails later: \(Phone.log)")
        await disarm(failing)
        expect(Phone.log.last == "alerts allowed", "and takes it back too: \(Phone.log)")
        Phone.alertsFault = -12_345
        let (deaf, none) = await armed()
        expect(none == nil && faults.all == ["arm -12345"] && Phone.log.last == "start", "a phone that refuses the wish: \(faults.all), \(Phone.log)")
        await disarm(deaf)
        expect(!Phone.log.contains("alerts allowed"), "it was never refused")
        Phone.alertsFault = 0
    }

    final class Faults: @unchecked Sendable { var all: [String] = [] }

    /// Armed with the app open, then taken by iOS while another app is in front.
    fileprivate static func interrupted() async -> StandbyDriver {
        Phone.reset()
        let foreground = StandbyForeground()
        foreground.isActive = true
        let driver = StandbyDriver(foreground)
        let fault = await driver.arm(.parMix, StandbyIntake { _ in })
        precondition(fault == nil && Phone.log.suffix(1) == ["start"], "\(Phone.log)")
        foreground.isActive = false
        driver.halt()
        (Phone.active, Phone.log) = (false, [])
        return driver
    }
}

// MARK: the center with the driver in it

/// `StandbyEngine` without what needs UIKit: the center talks to it, and it hands everything to the driver.
@MainActor private final class Audio: StandbyAudio {
    var onEvent: ((StandbyAudioEvent) -> Void)?
    var onFault: ((StandbyFault, StandbyFault.Site) -> Void)?
    let readings = StandbyReadings(out: .speaker, input: .micBuiltIn, rate: 48_000)
    let foreground = StandbyForeground()
    private lazy var driver = StandbyDriver(foreground)
    /// Calls that wait for the driver's answer.
    private(set) var waiting = 0

    private func ask<Answer>(_ call: () async -> Answer) async -> Answer {
        waiting += 1
        defer { waiting -= 1 }
        return await call()
    }
    func arm(_ recipe: StandbyRecipe, samples: @escaping @Sendable ([Float]) -> Void) async -> StandbyFault? {
        await ask { await driver.arm(recipe, StandbyIntake { _ in }) }
    }
    #if HM_RESUME_PLAN
    func resume(_ plan: StandbyResumePlan, more: Bool) async -> StandbyTry { await ask { await driver.resume(plan, more: more) } }
    #else
    func resume() async -> StandbyFault? { await ask { await driver.resume() } }
    #endif
    func restart() async -> StandbyFault? { await ask { await driver.restart() } }
    func halt() { driver.halt() }
    func disarm() { driver.disarm {} }
    func watch() {}
    func checkCall() {}
    func checkRoute() {}
}

@MainActor private final class Joined {
    let clock = ManualClock(), audio = Audio()
    private(set) var center: StandbyCenter!, told: [Int] = []
    private var from = 0
    private let suite = "StandbyDriverTests-" + UUID().uuidString

    private init() {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: "hm.standby.enabled")
        var deps = StandbyDependencies(
            audio: audio, settings: StandbySettings(defaults: defaults), clock: clock, reporter: StandbyReporter(post: { { _ in } }),
            makeDetector: { ScriptedWakeDetector(events: []) },
            capabilities: { BridgeCapabilities(features: ["standby_v1"], deviceID: "phone", manageDevices: false) },
            tuning: { Data(#"{"v":1,"tuning":{}}"#.utf8) }, converse: { _ in })
        deps.notice = { [unowned self] on in if on { told.append(clock.nowMs - from) } }
        center = StandbyCenter(deps)
    }

    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    /// Armed with the app open, then another app came to the front, and iOS has just taken the microphone.
    static func interrupted() async -> Joined {
        Phone.reset()
        let rig = Joined()
        rig.audio.foreground.isActive = true
        rig.center.appPhase(.active)
        for _ in 0..<4_000 where rig.center.state != .listening { try? await Task.sleep(for: .microseconds(500)) }
        precondition(rig.center.state == .listening, "\(rig.center.state)")
        rig.audio.foreground.isActive = false
        rig.center.appPhase(.background)
        rig.audio.onEvent?(.interruptionBegan)
        Phone.active = false
        await rig.pass(seconds: 2)
        precondition(rig.center.state == .paused(.interrupted), "\(rig.center.state)")
        return rig
    }

    func ends() async {
        (from, Phone.log, Phone.at) = (clock.nowMs, [], 0)
        audio.onEvent?(.interruptionEnded)
        await settle()
    }

    /// Until the driver has answered and the center has heard it. The clock stands still meanwhile.
    private func settle() async {
        repeat {
            for _ in 0..<12 { await Task.yield() }
            if audio.waiting > 0 { try? await Task.sleep(for: .microseconds(100)) }
        } while audio.waiting > 0
        for _ in 0..<12 { await Task.yield() }
    }

    func pass(seconds: Int) async {
        await settle()
        for _ in 0..<seconds * 10 {
            clock.advance(by: 100)
            Phone.at = clock.nowMs - from
            await settle()
        }
    }
}

// MARK: the stand-ins

/// What was asked of iOS, and what it answers.
enum Phone {
    nonisolated(unsafe) static var log: [String] = []
    nonisolated(unsafe) static var active = false
    /// What activations and engine starts say, one after the other, 0 for nothing wrong. The last answer stays.
    nonisolated(unsafe) static var refusals = [0], engineFaults = [0]
    nonisolated(unsafe) static var alertsFault = 0
    /// Milliseconds since iOS said that the interruption is over, written before each call when there is such a time.
    nonisolated(unsafe) static var at: Int?
    static let session = AVAudioSession.sharedInstance()

    static func next(_ answers: inout [Int]) -> Int { answers.count > 1 ? answers.removeFirst() : answers[0] }

    static func reset() {
        (log, active, refusals, engineFaults, at) = ([], false, [0], [0], nil)
        session.category = .soloAmbient
        session.categoryOptions = []
    }

    static func call(_ name: String, _ code: Int, domain: String = NSOSStatusErrorDomain) throws {
        log.append((at.map { "\($0) " } ?? "") + name + (code == 0 ? "" : " " + (StandbyFault(code: code).fourCC ?? "\(code)")))
        if code != 0 { throw NSError(domain: domain, code: code) }
    }
}

final class AVAudioSessionPortDescription {
    let uid = "built-in", portType = AVAudioSession.Port.builtInMic
}

final class AVAudioSession: @unchecked Sendable {
    enum Category { case playAndRecord, soloAmbient }
    enum Mode { case `default` }
    enum Port { case builtInMic }
    struct CategoryOptions: OptionSet {
        let rawValue: Int
        static let mixWithOthers = Self(rawValue: 1), defaultToSpeaker = Self(rawValue: 2), allowBluetoothA2DP = Self(rawValue: 4)
    }
    struct SetActiveOptions: OptionSet {
        let rawValue: Int
        static let notifyOthersOnDeactivation = Self(rawValue: 1)
    }
    struct Route { let inputs: [AVAudioSessionPortDescription] }

    nonisolated(unsafe) private static let one = AVAudioSession()
    static func sharedInstance() -> AVAudioSession { one }

    var category = Category.soloAmbient, mode = Mode.default, categoryOptions: CategoryOptions = []
    var preferredInput: AVAudioSessionPortDescription?
    let availableInputs: [AVAudioSessionPortDescription]? = [AVAudioSessionPortDescription()]
    var currentRoute: Route { Route(inputs: availableInputs ?? []) }

    func setCategory(_ category: Category, mode: Mode, options: CategoryOptions) throws {
        try Phone.call("category", 0)
        (self.category, self.mode, categoryOptions) = (category, mode, options)
    }
    func setActive(_ on: Bool, options: SetActiveOptions = []) throws {
        try Phone.call(on ? "activate" : "deactivate", on ? Phone.next(&Phone.refusals) : 0)
        Phone.active = on
    }
    func setPreferredInput(_ input: AVAudioSessionPortDescription?) throws { preferredInput = input }
    func setAllowHapticsAndSystemSoundsDuringRecording(_ on: Bool) throws { try Phone.call("haptics \(on)", 0) }
    func setPrefersNoInterruptionsFromSystemAlerts(_ on: Bool) throws { try Phone.call(on ? "alerts refused" : "alerts allowed", Phone.alertsFault) }
}

/// The engine's calls, without an engine: the first buffer comes at once.
enum AudioEngineGuard {
    static func startInput(of engine: AVAudioEngine, tapSeconds: Double, block: @escaping AVAudioNodeTapBlock) throws {
        try Phone.call("start", Phone.active ? Phone.next(&Phone.engineFaults) : StandbyDriverTests.what, domain: "com.apple.coreaudio.avfaudio")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
        buffer.frameLength = 4_800
        block(buffer, AVAudioTime(sampleTime: 0, atRate: 48_000))
    }
    static func stopInput(of engine: AVAudioEngine) {}
}
