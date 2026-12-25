import Accelerate
import AVFAudio
import Foundation

/// The driver of App/Sources/Voice/Device/StandbyEngine.swift, its own code, on the Mac. Tests/run-swift.sh puts its text
/// behind this file, so that its private types can be used here. iOS's session and the engine calls are the stand-ins
/// below, which write down what is asked of them. That shows the order of the calls. What iOS answers to them on a phone
/// in his pocket it cannot show.
@main
struct StandbyDriverTests {
    static func main() async {
        await theSessionComesFirst()
        await aRefusalStartsNothing()
        await aStartThatFails()
        await alertsLeaveTheMicrophoneAlone()
        print("StandbyDriver: ok (the order of the real calls after an interruption, and what an arming asks for and takes back)")
    }

    /// An engine that starts on the session the interruption has just made inactive fails, as his phone said on 2026-12-25.
    static func theSessionComesFirst() async {
        let driver = await interrupted()
        let worked = await resume(driver)
        precondition(Phone.log == ["activate", "start"], "after an interruption the session comes first and one engine follows: \(Phone.log)")
        precondition(worked)
    }

    static func aRefusalStartsNothing() async {
        let driver = await interrupted()
        Phone.refusal = 561_017_449  // '!pri'
        let worked = await resume(driver)
        precondition(!worked && Phone.log == ["activate !pri"], "no engine on a session that iOS did not give back: \(Phone.log)")
    }

    static func aStartThatFails() async {
        let driver = await interrupted()
        Phone.engineFault = 2_003_329_396  // 'what'
        let worked = await resume(driver)
        precondition(!worked && Phone.log == ["activate", "start what"], "one engine for one activation: \(Phone.log)")
        #if HM_RESUME_PLAN
        Phone.log = []
        let done = await driver.resume(StandbyResumePlan(deactivation: .afterFailedStart), more: true)
        precondition(Phone.log == ["activate", "start what", "deactivate"] && done.calls.map(\.fault?.fourCC) == [nil, "what", nil], "\(Phone.log)")
        Phone.log = []
        let old = await driver.resume(StandbyResumePlan(order: .engineFirst), more: true)
        precondition(Phone.log == ["start what", "activate", "start what"] && old.calls.count == 3, "build 101's order: \(Phone.log)")
        // Media services were reset and took the category with them. Setting it again is for the foreground only (P2).
        (Phone.log, Phone.session.category) = ([], .soloAmbient)
        let lost = await driver.resume(StandbyResumePlan(), more: true)
        precondition(Phone.log.isEmpty && lost.hopeless == .categoryLost)
        #endif
    }

    /// While armed, a banner call and other alerts do not take the microphone. It is taken back at the end, also of an arming
    /// that failed, and a phone that says no is written down and armed all the same.
    static func alertsLeaveTheMicrophoneAlone() async {
        let faults = Faults()
        func armed(_ refusal: Int = 0) async -> (StandbyDriver, StandbyFault?) {
            Phone.reset()
            faults.all = []
            Phone.refusal = refusal
            let foreground = StandbyForeground()
            foreground.isActive = true
            let driver = StandbyDriver(foreground)
            driver.onFault = { fault, site in faults.all.append("\(site) \(fault.code)") }
            return (driver, await driver.arm(.parMix, StandbyIntake { _ in }))
        }
        func disarm(_ driver: StandbyDriver) async { await withCheckedContinuation { done in driver.disarm { done.resume() } } }
        let (driver, fault) = await armed()
        precondition(fault == nil && Phone.log == ["category", "haptics true", "alerts refused", "activate", "start"], "nothing else is asked of the session: \(Phone.log)")
        Phone.log = []
        await disarm(driver)
        precondition(Phone.log == ["deactivate", "haptics false", "alerts allowed"] && faults.all.isEmpty, "\(Phone.log)")
        let (failing, no) = await armed(-50)
        precondition(no?.code == -50 && Phone.log.contains("alerts refused"))
        await disarm(failing)
        precondition(Phone.log.last == "alerts allowed", "\(Phone.log)")
        Phone.alertsFault = -12_345
        let (deaf, none) = await armed()
        precondition(none == nil && faults.all == ["arm -12345"] && Phone.log.last == "start", "\(faults.all), \(Phone.log)")
        await disarm(deaf)
        precondition(!Phone.log.contains("alerts allowed"), "it was never refused")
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

    /// True when the microphone is back.
    fileprivate static func resume(_ driver: StandbyDriver) async -> Bool {
        #if HM_RESUME_PLAN
        return await driver.resume(StandbyResumePlan(), more: true).fault == nil
        #else  // build 101, which had one order: this suite fails there
        return await driver.resume() == nil
        #endif
    }
}

// MARK: the stand-ins

/// What was asked of iOS, and what it answers.
enum Phone {
    nonisolated(unsafe) static var log: [String] = []
    nonisolated(unsafe) static var active = false
    /// What an activation and an engine start say, 0 for nothing wrong.
    nonisolated(unsafe) static var refusal = 0, engineFault = 0, alertsFault = 0
    static let session = AVAudioSession.sharedInstance()

    static func reset() {
        (log, active, refusal, engineFault) = ([], false, 0, 0)
        session.category = .soloAmbient
        session.categoryOptions = []
    }

    static func call(_ name: String, _ code: Int, domain: String = NSOSStatusErrorDomain) throws {
        log.append(name + (code == 0 ? "" : " " + (StandbyFault(code: code).fourCC ?? "\(code)")))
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
        try Phone.call(on ? "activate" : "deactivate", on ? Phone.refusal : 0)
        Phone.active = on
    }
    func setPreferredInput(_ input: AVAudioSessionPortDescription?) throws { preferredInput = input }
    func setAllowHapticsAndSystemSoundsDuringRecording(_ on: Bool) throws { try Phone.call("haptics \(on)", 0) }
    func setPrefersNoInterruptionsFromSystemAlerts(_ on: Bool) throws { try Phone.call(on ? "alerts refused" : "alerts allowed", Phone.alertsFault) }
}

/// The engine's calls, without an engine: the first buffer comes at once.
enum AudioEngineGuard {
    static func startInput(of engine: AVAudioEngine, tapSeconds: Double, block: @escaping AVAudioNodeTapBlock) throws {
        try Phone.call("start", Phone.active ? Phone.engineFault : 2_003_329_396, domain: "com.apple.coreaudio.avfaudio")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
        buffer.frameLength = 4_800
        block(buffer, AVAudioTime(sampleTime: 0, atRate: 48_000))
    }
    static func stopInput(of engine: AVAudioEngine) {}
}
