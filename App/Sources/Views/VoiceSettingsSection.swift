import SwiftUI

/// Settings > Voice. The local output test works even if the Mac or speech service is down.
struct VoiceSettingsSection: View {
    let available: Bool
    @AppStorage(VoiceSettings.voiceKey) private var voice = VoiceSettings.Voice.female.rawValue
    @AppStorage(VoiceSettings.toneKey) private var tone = VoiceSettings.Tone.normal.rawValue
    @AppStorage(VoiceSettings.replyPaceKey) private var replyPace = VoiceReplyPace.default.rawValue
    @AppStorage(VoiceSettings.talkModeKey) private var talkMode = VoiceTalkMode.handsFree.rawValue
    @AppStorage(VoiceSettings.headsetMicrophoneKey) private var headsetMicrophone = false
    @AppStorage(VoiceDiagnostics.sharingKey) private var shareDiagnostics = false
    @State private var words = VoiceWords()
    /// The model is on this iPhone (a quick look); its size is measured once the section shows, off the main thread.
    @State private var installed = VoiceModelStore.isInstalled()
    @State private var modelBytes: Int64?
    @State private var confirmDelete = false
    @State private var deleteProblem: String?

    var body: some View {
        Section {
            if available || installed {
                Picker("Voice", selection: $voice) {
                    ForEach(VoiceSettings.Voice.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .accessibilityHint("The voice the Mac speaks replies in. Used from the next time voice mode starts.")
                Picker("Tone", selection: $tone) {
                    ForEach(VoiceSettings.Tone.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .accessibilityHint("How replies sound by default. Used from the next time voice mode starts.")
                Picker("Talk mode", selection: $talkMode) {
                    ForEach(VoiceTalkMode.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Picker("Wait before replying", selection: $replyPace) {
                    ForEach(VoiceReplyPace.allCases) { pace in
                        VStack(alignment: .leading) {
                            Text(pace.label)
                            Text(pace.detail).font(.footnote).foregroundStyle(HMDesign.text2)
                        }
                        .tag(pace.rawValue)
                    }
                }
                .pickerStyle(.navigationLink)
                .disabled(talkMode == VoiceTalkMode.holdToTalk.rawValue)
                NavigationLink { VoiceWordsView(words: words) } label: {
                    LabeledContent("Personal words", value: words.words.isEmpty ? "None" : "\(words.words.count)")
                }
                .accessibilityIdentifier("settings.voiceWords")
                LabeledContent("Speech model", value: modelLabel)
                    .accessibilityIdentifier("settings.voiceModel")
                if (modelBytes ?? 0) > 0 {
                    Button("Delete Speech Model", role: .destructive) { confirmDelete = true }
                }
                if let deleteProblem { Text(deleteProblem).font(.footnote).foregroundStyle(HMDesign.warningText) }
            }
            Toggle(isOn: $headsetMicrophone) {
                LabeledContent {
                    EmptyView()
                } label: {
                    Text("Use headset microphone")
                    Text("On: replies sound like a phone call over Bluetooth.")
                }
            }
            .accessibilityIdentifier("settings.voiceHeadsetMicrophone")
            VoiceTestSoundRow()
            Toggle("Share voice diagnostics with your Mac", isOn: $shareDiagnostics)
        } header: { HMHeader("Voice") } footer: {
            Text("Diagnostics include playback counts, audio routes and errors from new voice sessions. No words or recordings.")
            if available || installed { Text(VoiceSettings.attribution) }
        }
        .hmRows()
        .confirmationDialog("Delete the speech model?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete Speech Model", role: .destructive) { deleteModel() }
        } message: {
            Text("Voice mode asks before downloading it again, about \(VoiceBarText.size(VoiceModelStore.downloadEstimateBytes)).")
        }
        .task { await measure() }
    }

    private var modelLabel: String {
        guard let modelBytes else { return "…" }
        return modelBytes > 0 ? VoiceBarText.size(modelBytes) + " on this iPhone" : "Downloads on first use"
    }

    private func measure() async {
        let bytes = await Task.detached(priority: .utility) { VoiceModelStore.bytesOnDisk() }.value
        modelBytes = bytes
        installed = bytes > 0
    }

    private func deleteModel() {
        do {
            try VoiceModelStore.deleteAll()
            deleteProblem = nil
        } catch {
            deleteProblem = "The model couldn’t be deleted: \(error.localizedDescription)"
        }
        Task { await measure() }
    }
}

private struct VoiceTestSoundRow: View {
    @State private var test: Task<Void, Never>?
    @State private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                result = nil
                test = Task {
                    defer { test = nil }
                    do { result = try await VoiceTestSound.play() }
                    catch is CancellationError { }
                    catch { result = error.localizedDescription }
                }
            } label: {
                Label(test == nil ? "Play test sound" : "Testing audio…", systemImage: "speaker.wave.2")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(test != nil)
            .accessibilityIdentifier("settings.voiceTestSound")
            if let result {
                Text(result).font(.footnote).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .onDisappear { test?.cancel() }
    }
}

/// Settings > Voice > Personal words: add a name or term, swipe one away.
struct VoiceWordsView: View {
    let words: VoiceWords
    @State private var entry = ""
    @FocusState private var focused: Bool

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField("Add a name or term", text: $entry)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                        .submitLabel(.done)
                        .onSubmit(add)
                        .accessibilityIdentifier("voiceWords.entry")
                    Button("Add", action: add)
                        .disabled(entry.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let problem = words.problem { Text(problem).font(.footnote).foregroundStyle(HMDesign.warningText) }
            } footer: {
                Text("Voice mode spells these your way when it hears something close, like Zayd or Thermocline.")
            }
            .hmRows()
            if !words.words.isEmpty {
                Section {
                    ForEach(words.words, id: \.self) { Text($0) }
                        .onDelete { offsets in offsets.map { words.words[$0] }.forEach(words.remove) }
                } header: { HMHeader("\(words.words.count) word\(words.words.count == 1 ? "" : "s")") }
                .hmRows()
            }
        }
        .hmCanvas()
        .navigationTitle("Personal words")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { words.reload() }
    }

    private func add() {
        if words.add(entry) { entry = "" }
        focused = true
    }
}
