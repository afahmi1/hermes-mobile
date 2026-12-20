import SwiftUI

/// Settings > Voice: one compact section. Shown while the bridge offers voice mode, or while the speech model is on
/// this iPhone (so it can still be deleted).
struct VoiceSettingsSection: View {
    let available: Bool
    @AppStorage(VoiceSettings.voiceKey) private var voice = VoiceSettings.Voice.female.rawValue
    @AppStorage(VoiceSettings.toneKey) private var tone = VoiceSettings.Tone.normal.rawValue
    @AppStorage(VoiceDiagnostics.sharingKey) private var shareDiagnostics = false
    @State private var words = VoiceWords()
    /// The model is on this iPhone (a quick look); its size is measured once the section shows, off the main thread.
    @State private var installed = VoiceModelStore.isInstalled()
    @State private var modelBytes: Int64?
    @State private var confirmDelete = false
    @State private var deleteProblem: String?

    var body: some View {
        if available || installed {
            Section {
                Picker("Voice", selection: $voice) {
                    ForEach(VoiceSettings.Voice.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .accessibilityHint("The voice the Mac speaks replies in. Used from the next time voice mode starts.")
                Picker("Tone", selection: $tone) {
                    ForEach(VoiceSettings.Tone.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .accessibilityHint("How replies sound by default. Used from the next time voice mode starts.")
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
                Toggle("Share voice diagnostics with your Mac", isOn: $shareDiagnostics)
                Text("Playback counts, audio routes and errors from new voice sessions. No words or recordings.")
                    .font(.footnote).foregroundStyle(.secondary)
            } header: { HMHeader("Voice") } footer: {
                Text(VoiceSettings.attribution)
            }
            .hmRows()
            .confirmationDialog("Delete the speech model?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete Speech Model", role: .destructive) { deleteModel() }
            } message: {
                Text("Voice mode asks before downloading it again, about \(VoiceBarText.size(VoiceModelStore.downloadEstimateBytes)).")
            }
            .task { await measure() }
        }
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
