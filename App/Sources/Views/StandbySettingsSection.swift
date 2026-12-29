import AVFAudio
import SwiftUI

/// Settings > Voice > Wake phrase (docs/voice/STANDBY.md, section 9). `WakePhrasePanel` decides what it says and
/// `WakePhraseStore` does what its buttons say. Not there at all unless the bridge lists `standby_v1`.
struct StandbySettingsSection: View {
    let capabilities: BridgeCapabilities?
    @Environment(AppModel.self) private var app

    var body: some View {
        if let store { WakePhraseSection(store: store) }
    }

    private var store: WakePhraseStore? {
        #if DEBUG
        if let demo = WakePhraseDemo.shared { return demo.store }
        #endif
        return WakePhrasePanel.isShown(listed: capabilities?.standby, enabled: StandbySettings().enabled) ? .live(app) : nil
    }
}

private struct WakePhraseSection: View {
    let store: WakePhraseStore
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft = ""
    @State private var problem: WakePhraseCheck.Problem?
    @State private var question: Question?
    @State private var chat: String?
    @FocusState private var typing: Bool

    /// What is asked before something that costs data, or that he cannot take back.
    private enum Question: Equatable {
        case download(WakePhrasePanel.Model), delete, phrase(String)
    }

    var body: some View {
        let panel = store.panel
        Section {
            Toggle(isOn: Binding(get: { store.enabled }, set: { store.turn($0) })) {
                WakePhraseText("Listen for a wake phrase", detail: "Say it to start talking, even with the iPhone locked.")
            }
            .id("hm.settings.wakePhrase")
            .accessibilityIdentifier("wake.switch")
            .onAppear { store.look(); if !typing { draft = store.phrase } }
            .onChange(of: scenePhase) { if $1 == .active { store.look() } }
            .task(id: store.target) { chat = await WakePhraseChats.title(of: store.target, app: app) }
            if let step = panel.step {
                WakePhraseStepRows(step: step, busy: store.settling, id: "wake.step") { settle(panel) }
            } else if let line = panel.line {
                WakePhraseLineRow(line: line)
                if line.again { Button("Try Again") { store.again() }.accessibilityIdentifier("wake.again") }
            }
            phraseField
            NavigationLink { WakePhraseTeachingView(store: store) } label: {
                WakePhraseText("Teach it your voice", value: panel.taught, detail: panel.teachLine)
            }
            .disabled(!panel.canTeach)
            .id("hm.settings.wakeTeach")
            .accessibilityIdentifier("wake.teach")
            NavigationLink { WakePhraseChatPicker(store: store) } label: {
                WakePhraseText("Chat", value: store.target.session == nil ? WakePhraseChats.new : chat ?? "One pinned chat",
                               detail: "Where your words go when it hears you.")
            }
            .accessibilityIdentifier("wake.chat")
            Toggle("Play a sound when it hears you", isOn: Binding(get: { store.earcon }, set: { store.earcon = $0 }))
                .accessibilityIdentifier("wake.sound")
            if panel.stepModel != .listening { model(panel.row(.listening), installed: panel.files[.listening] == .installed) }
        } header: { HMHeader("Wake phrase") } footer: {
            VStack(alignment: .leading, spacing: HMDesign.small) {
                Text(WakePhrasePanel.truths).accessibilityIdentifier("wake.truths")
                Text(WakePhrasePanel.attribution)
            }
            .foregroundStyle(HMDesign.text2)
        }
        .hmRows()
        .confirmationDialog(title, isPresented: Binding(get: { question != nil }, set: { if !$0 { answered() } }), titleVisibility: .visible,
                            presenting: question) { question in
            switch question {
            case .download(let model): Button("Download") { store.download(model) }
            case .delete: Button("Delete Listening Model", role: .destructive) { store.deleteListeningModel() }
            case .phrase(let text): Button("Change Phrase", role: .destructive) { store.accept(text); draft = store.phrase }
            }
        } message: { question in
            switch question {
            case .download(let model): Text(WakePhrasePanel.question(model).message)
            case .delete: Text("The wake phrase turns off. This frees 104 MB now, and iOS clears the rest when it needs the room. Getting it back is a new download.")
            case .phrase: Text("What it learned from your voice belongs to “\(store.phrase)” and is forgotten.")
            }
        }
    }

    private var title: String {
        switch question {
        case .download(let model): return WakePhrasePanel.question(model).title
        case .delete: return "Delete the listening model?"
        case .phrase(let text): return "Change the wake phrase to “\(text)”?"
        case nil: return ""
        }
    }

    // MARK: rows

    private var phraseField: some View {
        VStack(alignment: .leading, spacing: HMDesign.micro) {
            Text("Phrase").font(.footnote).foregroundStyle(HMDesign.text2).accessibilityHidden(true)
            // Vertical, so that a long phrase in large type goes on in a second line instead of behind dots.
            TextField(StandbySettings.defaultPhrase, text: $draft, axis: .vertical)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($typing)
                .onChange(of: typing) { if !$1 { propose() } }
                .onChange(of: draft) {
                    problem = nil
                    // Return makes a new line in a vertical field. Here it means done.
                    if $1.contains(where: \.isNewline) { draft = $1.filter { !$0.isNewline }; typing = false }
                }
                .accessibilityLabel("Wake phrase")
                .accessibilityIdentifier("wake.phrase")
            if let problem {
                Text(problem.text).font(.footnote).foregroundStyle(HMDesign.warningText).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("wake.phraseProblem")
            }
        }
    }

    @ViewBuilder private func model(_ row: WakePhrasePanel.Step, installed: Bool) -> some View {
        if installed {
            WakePhraseText("Listening model", value: row.text).accessibilityIdentifier("wake.model")
            Button("Delete Listening Model", role: .destructive) { question = .delete }.accessibilityIdentifier("wake.delete")
        } else {
            WakePhraseStepRows(step: row, busy: false, blocks: false, id: "wake.model") { act(on: .listening) }
        }
        if let problem = store.deleteProblem { Text(problem).font(.footnote).foregroundStyle(HMDesign.warningText) }
    }

    // MARK: what the buttons do

    private func settle(_ panel: WakePhrasePanel) {
        if let model = panel.stepModel { act(on: model) } else if panel.need == .phrase { typing = true } else { Task { await store.settle() } }
    }

    /// One question before the first byte. After a failure he has already said yes.
    private func act(on model: WakePhrasePanel.Model) {
        switch store.files[model] {
        case .downloading: store.stop(model)
        case .failed: store.download(model)
        case .missing, .installed, nil: question = .download(model)
        }
    }

    private func propose() {
        switch store.propose(draft) {
        case .refused(let why): problem = why
        case .asks: question = .phrase(draft.trimmingCharacters(in: .whitespacesAndNewlines))
        case .unchanged, .accepted: draft = store.phrase
        }
    }

    /// Also when he taps beside the question: then the field shows the phrase that still holds.
    private func answered() {
        if case .phrase = question { draft = store.phrase }
        question = nil
    }
}

// MARK: parts the section and its screens share

/// A title with its value beside it, or under it when the type is large, and a line of explanation.
struct WakePhraseText: View {
    let title: String
    var value: String?, detail: String?

    init(_ title: String, value: String? = nil, detail: String? = nil) { (self.title, self.value, self.detail) = (title, value, detail) }

    var body: some View {
        VStack(alignment: .leading, spacing: HMDesign.micro) {
            if let value {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(title)
                        Spacer(minLength: HMDesign.small)
                        Text(value).foregroundStyle(HMDesign.text2)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                        Text(value).foregroundStyle(HMDesign.text2)
                    }
                }
            } else {
                Text(title)
            }
            if let detail { Text(detail).font(.footnote).foregroundStyle(HMDesign.text2) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

/// One thing to settle: its line, its progress, and its one button in a row of its own.
private struct WakePhraseStepRows: View {
    let step: WakePhrasePanel.Step
    let busy: Bool
    /// The wake phrase waits for this one.
    var blocks = true
    let id: String
    let act: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: HMDesign.small) {
            HStack(alignment: .firstTextBaseline, spacing: HMDesign.small) {
                if blocks, step.progress == nil, !typeSize.isAccessibilitySize { Image(systemName: "exclamationmark.circle").foregroundStyle(HMDesign.caution).accessibilityHidden(true) }
                Text(step.text).fixedSize(horizontal: false, vertical: true)
            }
            if let progress = step.progress { ProgressView(value: progress).tint(HMDesign.accent).accessibilityHidden(true) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(step.progress == nil ? [] : .updatesFrequently)
        .accessibilityIdentifier(id)
        Button(action: act) {
            HStack {
                Text(step.action)
                Spacer(minLength: HMDesign.small)
                if busy { ProgressView().accessibilityLabel("Checking") }
            }
        }
        .disabled(busy)
        .accessibilityIdentifier(id + "Action")
    }
}

private struct WakePhraseLineRow: View {
    let line: WakePhrasePanel.Line
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: HMDesign.small) {
            // The words say it all. Large type needs the room.
            if !typeSize.isAccessibilitySize {
                Group {
                    switch line.tone {
                    case .on: Image(systemName: "waveform").foregroundStyle(HMDesign.success)
                    case .waiting: ProgressView().controlSize(.small)
                    case .paused: Image(systemName: "pause.circle").foregroundStyle(HMDesign.caution)
                    case .failed: Image(systemName: "exclamationmark.triangle").foregroundStyle(HMDesign.warningText)
                    }
                }
                .accessibilityHidden(true)
            }
            Text(line.text).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("wake.line")
    }
}

// MARK: the real phone

extension FluidWakeDetector: WakeSpelling {}

extension WakePhraseStore {
    private static var kept: WakePhraseStore?

    /// The app's one. A download goes on in it when he leaves Settings.
    static func live(_ app: AppModel) -> WakePhraseStore {
        if let kept, kept.center === app.standby { return kept }
        let store = WakePhraseStore(center: app.standby, settings: StandbySettings(), phone: .real(app))
        kept = store
        return store
    }
}

extension WakePhraseStore.Phone {
    /// Where `FluidWakeDetector` keeps its models. It has no call to delete them yet.
    private static var listeningModel: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Voice/WakeModels")
    }

    @MainActor
    static func real(_ app: AppModel) -> Self {
        Self(
            microphone: {
                switch AVAudioApplication.shared.recordPermission {
                case .granted: return .allowed
                case .denied: return .off
                default: return .notAsked
                }
            },
            askMicrophone: { _ = await AVAudioApplication.requestRecordPermission() },
            openSettings: { URL(string: UIApplication.openSettingsURLString).map { UIApplication.shared.open($0) } },
            signIn: { [weak app] in if DemoMode.sample { app?.leaveSample() } else { app?.signInAgain() } },
            askConsent: { [weak app] in await app?.askWakePhraseConsent() },
            callMac: { [weak app] in
                await app?.refreshBots()
                _ = try? await API.shared.capabilities()
            },
            isInstalled: { $0 == .speech ? VoiceModelStore.isInstalled() : FluidWakeDetector.isInstalled() },
            download: { model, progress in
                do {
                    switch model {
                    case .speech: try await FluidVoiceRecognizer().prepare { progress($0) }
                    case .listening: try await FluidWakeDetector().downloadModels(progress: progress)
                    }
                } catch FluidVoiceRecognizer.Failure.noRoom {
                    throw WakePhraseStore.Failure(text: "There isn’t enough room on this iPhone. Free about 500 MB and try again.")
                } catch FluidWakeDetector.Failure.noRoom {
                    throw WakePhraseStore.Failure(text: "There isn’t enough room on this iPhone. Free about 800 MB and try again.")
                }
            },
            deleteListeningModel: {
                guard let folder = listeningModel, FileManager.default.fileExists(atPath: folder.path) else { return }
                try FileManager.default.removeItem(at: folder)
            },
            phraseProblem: { WakePhraseCheck.problem($0) ?? (try? FluidWakeDetector.phraseProblem($0)) })
    }
}

extension AppModel {
    /// Asks for everyone who gets what he says after the wake phrase: the pinned chat's providers, or those of the bot a new
    /// chat starts with. The same ones Standby looks for before it arms.
    fileprivate func askWakePhraseConsent() async {
        if !botsLoaded { await refreshBots() }
        let target = StandbyTarget(StandbySettings().chat)
        if let session = target.session, let chat = openChats.map(\.1).first(where: { $0.profile == target.profile && $0.sessionId == session }) {
            _ = await AIConsent.shared.request(chat.aiRecipients, sample: false)
        } else if let bot = target.profile.flatMap(bot) ?? bot("default") ?? bots.first {
            let catalog = catalogScope(bot.id).flatMap { catalogStore.state($0).catalog }
            _ = await AIConsent.shared.request(
                AIConsent.recipients(primary: bot.provider, fallbacks: bot.fallbacks?.map(\.provider) ?? [], catalog: catalog), sample: false)
        }
    }
}
