import Foundation
import Observation

/// The app's one voice mode. A chat screen can come and go without owning the underlying conversation.
@MainActor @Observable
final class VoiceCenter {
    enum Origin { case screen, standby }

    private struct Owner {
        let chat: VoiceChat
        let origin: Origin
        let mode: VoiceMode
    }

    private var owner: Owner?
    private(set) var available = false
    private(set) var draftsListed = false
    @ObservationIgnored private var capabilityRead: Task<BridgeCapabilities?, Never>?
    @ObservationIgnored private var startRequest = UUID()
    @ObservationIgnored private let makeMode: (Origin) -> VoiceMode
    @ObservationIgnored private let readCapabilities: () async throws -> BridgeCapabilities
    @ObservationIgnored private let standbyReady: (VoiceChat) -> Bool

    init(makeMode: @escaping (Origin) -> VoiceMode,
         readCapabilities: @escaping () async throws -> BridgeCapabilities,
         standbyReady: @escaping (VoiceChat) -> Bool) {
        self.makeMode = makeMode
        self.readCapabilities = readCapabilities
        self.standbyReady = standbyReady
    }

    var session: VoiceSession? { owner?.mode.session }
    var origin: Origin? { session == nil ? nil : owner?.origin }

    /// The bar, notice and download question belong to this chat only. The same ChatModel is used when an
    /// existing chat opens or a draft acquires its server ID.
    func mode(for chat: VoiceChat) -> VoiceMode? { owner?.chat === chat ? owner?.mode : nil }

    func refreshCapabilities() async {
        let request = capabilityRead ?? Task { [readCapabilities] in try? await readCapabilities() }
        capabilityRead = request
        let caps = await request.value
        guard capabilityRead == request else { return }  // already published, or the gateway changed
        capabilityRead = nil
        available = caps?.voice == true
        draftsListed = caps?.voiceDrafts == true
        owner?.mode.draftsListed = draftsListed
    }

    func beginFromScreen(_ chat: VoiceChat) {
        startRequest = UUID()
        if let current = mode(for: chat), current.isOn || current.askingToDownload { return }
        let mode = makeMode(.screen)
        replaceOwner(chat, origin: .screen, mode: mode)
        mode.begin(chat)
    }

    /// Headless callers do not ask permission or offer a download. Only a ready start replaces current voice.
    @discardableResult func beginFromStandby(_ chat: VoiceChat) async -> Bool {
        let request = UUID()
        startRequest = request
        await refreshCapabilities()
        guard !Task.isCancelled, request == startRequest, available, standbyReady(chat) else { return false }
        let mode = makeMode(.standby)
        guard mode.modelsReady else { return false }
        replaceOwner(chat, origin: .standby, mode: mode)
        mode.begin(chat, offerDownload: false)
        return mode.isOn
    }

    func chatDidDisappear(_ chat: VoiceChat) {
        guard owner?.origin == .screen, owner?.chat === chat else { return }
        clearOwner()
    }

    func appBecameActive() { session?.appBecameActive() }
    func appEnteredBackground() { session?.appEnteredBackground() }

    func stop() {
        startRequest = UUID()
        clearOwner()
    }

    func gatewayWillChange() {
        stop()
        capabilityRead?.cancel()
        capabilityRead = nil
        available = false
        draftsListed = false
    }

    private func replaceOwner(_ chat: VoiceChat, origin: Origin, mode: VoiceMode) {
        clearOwner()
        mode.draftsListed = draftsListed
        owner = Owner(chat: chat, origin: origin, mode: mode)
    }

    private func clearOwner() {
        let previous = owner?.mode
        owner = nil
        previous?.declineDownload()
        previous?.end()
    }
}
