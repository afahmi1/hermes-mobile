import Foundation

@main @MainActor
struct VoiceCenterTests {
    static func main() async {
        await oneSessionAcrossChats()
        await standbyWithoutAScreen()
        await supersededStartBeforeItsTaskRuns()
        await noHeadlessPrompts()
        await gatewayChangeInvalidatesPendingWake()
        print("VoiceCenter: ok (5 ownership and lifecycle scenarios)")
    }

    static func oneSessionAcrossChats() async {
        let rig = Fixture(), first = FakeChat(), second = FakeChat()
        rig.center.beginFromScreen(first)
        await waitFor { rig.center.session?.state == .listening }
        let before = rig.center.session
        precondition(rig.center.mode(for: first)?.isOn == true)
        precondition(rig.center.mode(for: second) == nil)
        rig.center.chatDidDisappear(second)
        precondition(rig.center.session === before)

        rig.center.beginFromScreen(second)
        precondition(before?.state == .idle && rig.audio[0].stops == 1)
        precondition(rig.center.session !== before && rig.center.mode(for: first) == nil)
        rig.center.chatDidDisappear(first)  // a late disappearance of the old screen
        await waitFor { rig.center.session?.state == .listening }
        precondition(rig.audio.filter(\.isRunning).count == 1)
        rig.center.chatDidDisappear(second)
        precondition(rig.center.session == nil && rig.audio.allSatisfy { !$0.isRunning })
    }

    static func standbyWithoutAScreen() async {
        let rig = Fixture(), screen = FakeChat(), target = FakeChat()
        rig.features = ["voice_v1"]
        await rig.center.refreshCapabilities()
        rig.center.beginFromScreen(screen)
        await waitFor { rig.center.session?.state == .listening }
        rig.features.append("voice_draft_v1")
        let began = await rig.center.beginFromStandby(target)
        precondition(began && rig.reads == 2 && rig.draftsUsed == [false, true])
        precondition(!rig.audio[0].isRunning && rig.center.mode(for: screen) == nil)
        await waitFor { rig.center.session?.state == .listening }
        let running = rig.center.session
        precondition(rig.center.origin == .standby && rig.center.mode(for: target)?.session === running)
        precondition(rig.center.mode(for: target)?.isOn == true, "opening its chat shows the already running bar")

        running?.beginTalkHold()
        precondition(running?.isHoldingToTalk == true)
        rig.center.appEnteredBackground()
        precondition(running?.isHoldingToTalk == false)
        rig.audio[1].onEvent?(.interruptionBegan)
        precondition(running?.state == .paused)
        rig.center.appBecameActive()
        precondition(running?.state == .listening && rig.audio[1].starts == 2)

        rig.center.chatDidDisappear(target)
        precondition(rig.center.session === running && rig.audio[1].isRunning)
        rig.center.gatewayWillChange()
        precondition(rig.center.session == nil && !rig.center.available && !rig.center.draftsListed && !rig.audio[1].isRunning)
    }

    static func supersededStartBeforeItsTaskRuns() async {
        let rig = Fixture(), first = FakeChat(), second = FakeChat()
        rig.center.beginFromScreen(first)
        rig.center.beginFromScreen(second)
        await waitFor { rig.center.session?.state == .listening }
        precondition(rig.transports[0].calls("create").isEmpty && rig.audio[0].starts == 0)
        precondition(rig.audio[1].starts == 1)
        rig.center.stop()
    }

    static func noHeadlessPrompts() async {
        let rig = Fixture(), screen = FakeChat(), target = FakeChat()
        rig.installed = false
        rig.center.beginFromScreen(screen)
        let question = rig.center.mode(for: screen)
        precondition(question?.askingToDownload == true)
        let missingModels = await rig.center.beginFromStandby(target)
        precondition(!missingModels && rig.center.mode(for: target) == nil && question?.askingToDownload == true)
        rig.center.chatDidDisappear(screen)
        precondition(question?.askingToDownload == false && rig.center.mode(for: screen) == nil)
        question?.agreeToDownload()
        precondition(rig.audio.isEmpty, "the old alert cannot start a session after the chat leaves")

        rig.installed = true
        rig.ready = false
        let missingPermission = await rig.center.beginFromStandby(target)
        precondition(!missingPermission && rig.center.session == nil)
        rig.ready = true
        rig.features = []
        let missingCapability = await rig.center.beginFromStandby(target)
        precondition(!missingCapability && !rig.center.available && rig.audio.isEmpty)
    }

    static func gatewayChangeInvalidatesPendingWake() async {
        let rig = Fixture()
        rig.delayRead = true
        let wake = Task { await rig.center.beginFromStandby(FakeChat()) }
        await waitFor { rig.pendingRead != nil }
        rig.center.gatewayWillChange()
        // Simulate a client that answers despite cancellation, after the gateway has changed.
        rig.pendingRead?.resume(returning: BridgeCapabilities(features: ["voice_v1", "voice_draft_v1"],
                                                             deviceID: "old", manageDevices: false))
        rig.pendingRead = nil
        let began = await wake.value
        precondition(!began && !rig.center.available && !rig.center.draftsListed && rig.audio.isEmpty)
    }

    static func waitFor(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        precondition(condition(), "the expected transition did not arrive")
    }

    @MainActor final class Fixture {
        var features = ["voice_v1", "voice_draft_v1"]
        var installed = true
        var ready = true
        var reads = 0
        var delayRead = false
        var pendingRead: CheckedContinuation<BridgeCapabilities, Never>?
        var audio: [FakeAudio] = []
        var transports: [FakeTransport] = []
        var draftsUsed: [Bool] = []

        lazy var center = VoiceCenter(makeMode: { [unowned self] _ in
            VoiceMode(make: { [unowned self] chat, drafts in
                let player = FakeAudio(), transport = FakeTransport()
                audio.append(player)
                transports.append(transport)
                draftsUsed.append(drafts)
                return VoiceSession(chat: chat, dependencies: VoiceSessionDependencies(
                    transport: transport, audio: player, recognizer: ScriptedVoiceRecognizer(),
                    clock: ManualClock(), talkMode: .holdToTalk, drafts: drafts))
            }, modelsInstalled: { [unowned self] in installed })
        }, readCapabilities: { [unowned self] in
            reads += 1
            if delayRead { return await withCheckedContinuation { pendingRead = $0 } }
            return BridgeCapabilities(features: features, deviceID: "test", manageDevices: false)
        }, standbyReady: { [unowned self] _ in ready })
    }
}
