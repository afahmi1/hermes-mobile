import SwiftUI
import UserNotifications

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var confirmSignOut = false
    @State private var localSignOut = false
    @State private var addingGateway = false
    @State private var gatewayError: String?
    @State private var capabilities: BridgeCapabilities?
    #if DEBUG
    /// Screenshot QA: `-HMOpenAddons 1` opens Add-ons at launch.
    @State private var debugSwitchSettings = UserDefaults.standard.bool(forKey: "HMOpenSwitchSettings")
    @State private var debugAddons = UserDefaults.standard.bool(forKey: "HMOpenAddons")
    #endif
    @State private var forgetting: URL?
    @State private var confirmDeleteDrafts = false

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    /// Reachability is a count only once the bot list has loaded; before then it is unknown, not zero.
    private var botsSummary: String {
        if app.loadError != nil { return "Unavailable" }
        guard app.botsLoaded else { return "Checking…" }
        if app.bots.isEmpty { return "No bots reported" }
        return "\(app.bots.filter(\.reachable).count) of \(app.bots.count) reachable"
    }

    @State private var showWhatsNew = false
    var body: some View {
        NavigationStack {
            Form {
                if DemoMode.sample {
                    Section {
                        Button("Leave Sample Mode") { app.leaveSample() }
                    } header: { HMHeader("Sample mode") } footer: {
                        Text("These chats are samples stored on this iPhone. Leave to sign in to Hermes on your Mac.").foregroundStyle(HMDesign.text2)
                    }.hmRows()
                }
                // Where this phone is connected, as one card. Other gateways live one tap in.
                Section {
                    Button("What's new") { showWhatsNew = true }
                    Link("Help and Feedback", destination: Legal.support)
                }.hmRows()
                AIPrivacySection()
                if !DemoMode.isOn {
                    Section {
                        NavigationLink {
                            GatewaysPage(addingGateway: $addingGateway, gatewayError: $gatewayError, forgetting: $forgetting)
                        } label: { GatewayCardLabel() }
                    }.hmRows()
                }
                AppearanceSection()
                Section(header: HMHeader("Hermes")) {
                    NavigationLink { ModelSwitchSettings() } label: {
                        SettingsRow("Model switching", "arrow.triangle.2.circlepath", .indigo)
                    }
                    NavigationLink { SettingsBotsList() } label: {
                        SettingsRow("Bots", PrometheusIcon.botFilled.symbol, .indigo, value: botsSummary)
                    }
                    .accessibilityIdentifier("settings.bots")
                    .accessibilityHint("Shows every bot and whether it is reachable")
                    if capabilities?.addons == true {
                        NavigationLink { AddonsView(profile: "default") } label: {
                            SettingsRow("Add-ons", PrometheusIcon.puzzleFilled.symbol, .teal, value: "Skills, plugins, MCP")
                        }
                        .accessibilityHint("Browse and install Skills Hub skills, plugins and MCP servers")
                    }
                    if capabilities?.announces == true {
                        NavigationLink { NotificationSettingsView() } label: {
                            SettingsRow("Notifications", "bell.badge.fill", .red)
                        }
                        .accessibilityIdentifier("settings.notifications")
                        .accessibilityHint("Choose which notifications this phone gets")
                    }
                    if let caps = capabilities, caps.features.contains("device_grants") {
                        NavigationLink { DeviceAccessView(capabilities: caps) } label: {
                            SettingsRow("Devices", "iphone", .blue)
                        }
                    }
                    NavigationLink { DeletionPinView() } label: { SettingsRow("Deletion PIN", "lock.fill", .orange) }
                        .accessibilityIdentifier("settings.deletionPin")
                        .accessibilityHint("Choose or change the PIN that protects archiving projects and bots")
                }.hmRows()
                VoiceSettingsSection(available: capabilities?.voice == true)
                StandbySettingsSection(capabilities: capabilities)
                ProviderUsageSection()
                DraftsSection(confirmDelete: $confirmDeleteDrafts)
                DiagnosticsSection()
                Section {
                    if !DemoMode.isOn {
                        Button("Sign Out", role: .destructive) { confirmSignOut = true }
                    }
                } footer: {
                    HStack(spacing: 6) {
                        GodfireMark(monochrome: true).frame(width: 14).accessibilityHidden(true)
                            .foregroundStyle(HMTheme.isThermocline ? HMDesign.text3 : Color.primary)
                        Text("Prometheus \(appVersion)")
                    }
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 8)
                        .accessibilityLabel("App version \(appVersion)")
                }.hmRows()
            }
            #if DEBUG
            .modifier(SettingsScrollHook())
            #endif
            .hmCanvas(tabEdge: .always)
            .navigationTitle("Settings")
            .sheet(isPresented: $showWhatsNew) { WhatsNewSheet() }
            #if DEBUG
            .navigationDestination(isPresented: $debugSwitchSettings) { ModelSwitchSettings() }
            .navigationDestination(isPresented: $debugAddons) { AddonsView(profile: "default") }
            #endif
            .sheet(isPresented: $addingGateway) { SignInView(adding: true) }
            .task(id: app.inboxAccount) {
                capabilities = nil
                let caps = try? await API.shared.capabilities()
                if !Task.isCancelled { capabilities = caps }
            }
            .navigationDestination(for: ChatRef.self) { ChatView(ref: $0) }
            .refreshable {
                async let health: Void = app.refreshHealth()
                async let bots: Void = app.refreshBots()
                await app.status.refresh(force: true, app: app)
                _ = await (health, bots)
            }
            .confirmationDialog("Remove this gateway from the phone?", isPresented: Binding(
                get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
            ), titleVisibility: .visible, presenting: forgetting) { url in
                Button("Remove " + SavedGateways.displayName(url), role: .destructive) {
                    Task { await app.forgetGateway(url) }
                }
            } message: { _ in
                Text("Its saved sign-in and cached chats are deleted from this phone. Unsent drafts stay and come back when you sign in to it again.")
            }
            .confirmationDialog("Delete unsent drafts on this phone?", isPresented: $confirmDeleteDrafts, titleVisibility: .visible) {
                Button("Delete Drafts", role: .destructive) { app.deleteDraftsOnThisPhone() }
            } message: {
                Text("Every unsent draft for this Mac is removed from this phone. Copies backed up on the Mac stay until you send or clear them there.")
            }
            .confirmationDialog("Sign out of this server?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) {
                    Task {
                        let account = app.inboxAccount
                        do {
                            try await API.shared.revokeDevice("current")
                        } catch APIError.http(let code, _) where code == 401 || code == 404 {
                            // Already revoked, or this older bridge predates device grants.
                        } catch {
                            if account == app.inboxAccount { localSignOut = true }
                            return
                        }
                        if account == app.inboxAccount { app.signOut() }
                    }
                }
            }
            .confirmationDialog("The bridge couldn’t confirm revocation.", isPresented: $localSignOut, titleVisibility: .visible) {
                Button("Sign Out on This Phone", role: .destructive) { app.signOut() }
                Button("Keep Signed In", role: .cancel) {}
            } message: {
                Text("Signing out here clears this phone. You can revoke its grant later on the host.")
            }
        }
    }
}

private struct ModelSwitchSettings: View {
    @AppStorage("contextSwitchMode") private var contextSwitchMode = "smart"
    @AppStorage("contextSwitchLimit") private var contextSwitchLimit = 0.5

    var body: some View {
        Form {
            Section {
                Picker("When switching models", selection: $contextSwitchMode) {
                    Text("Smart").tag("smart")
                    Text("Always ask").tag("ask")
                    Text("Always switch").tag("always")
                }
                .pickerStyle(.inline)
                if contextSwitchMode == "smart" {
                    Stepper("Ask at " + contextSwitchLimit.formatted(.currency(code: "USD")),
                            value: $contextSwitchLimit, in: 0...10, step: 0.05)
                }
            } footer: {
                Text("Smart checks the cost to re-read a large chat once. It asks if the price is unknown or reaches your limit. Cost and data-sharing warnings always ask.").foregroundStyle(HMDesign.text2)
            }.hmRows()
        }
        .scrollContentBackground(.hidden)
        .hmCanvas(tabEdge: .always)
        .navigationTitle("Model switching")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Unsent drafts: drafts from an earlier sign-in that couldn't be matched to one Mac, and the explicit delete.
/// Signing out never deletes drafts; this is the only place that does.
private struct DraftsSection: View {
    @Environment(AppModel.self) private var app
    @Binding var confirmDelete: Bool

    var body: some View {
        if app.signedIn && !DemoMode.isOn {
            Section {
                ForEach(app.recoverableDrafts) { orphan in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(orphan.drafts == 1 ? "1 draft from an earlier sign-in" : "\(orphan.drafts) drafts from an earlier sign-in")
                        Text(orphan.preview).font(.footnote).foregroundStyle(HMDesign.text2).lineLimit(2)
                        HStack {
                            Button("Move to This Mac") { app.adoptRecoverableDrafts(orphan.id) }
                            Spacer()
                            Button("Delete", role: .destructive) { app.deleteRecoverableDrafts(orphan.id) }
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 2)
                }
                Button("Delete Drafts on This Phone", role: .destructive) { confirmDelete = true }
            } header: { HMHeader("Drafts") } footer: {
                Text("Unsent drafts stay when you sign out and come back when you sign in again.").foregroundStyle(HMDesign.text2)
            }.hmRows()
        }
    }
}

/// Scroll diagnostics: counts of how the chat list moved, sent only to the signed-in Mac (`ScrollDiagnostics`).
private struct DiagnosticsSection: View {
    @Environment(AppModel.self) private var app
    @Bindable private var diagnostics = ScrollDiagnostics.shared

    var body: some View {
        if app.signedIn && !DemoMode.isOn {
            Section {
                Toggle("Share scroll diagnostics with your Mac", isOn: $diagnostics.sharing)
                    .accessibilityIdentifier("settings.scrollDiagnostics")
            } header: { HMHeader("Diagnostics") } footer: {
                Text("Counts of how chats scrolled and how smooth iOS measured it, sent only to your Mac when you leave the app. No messages, chat names or other content. Nothing is counted while this is off.").foregroundStyle(HMDesign.text2)
            }.hmRows()
        }
    }
}

/// What this phone hears about. The Mac keeps the choice per device and applies it to every push, so turning
/// replies off here doesn't change what an iPad signed in to the same Mac gets.
struct NotificationSettingsView: View {
    @State private var prefs: PushPrefs?
    @State private var error: String?
    @State private var saveSeq = 0
    @State private var systemStatus: UNAuthorizationStatus = .authorized
    @State private var badgeDisabled = false

    var body: some View {
        Form {
            if systemStatus == .denied {
                Section {
                    Label("Notifications are turned off for Prometheus in iOS Settings.", systemImage: "bell.slash.fill")
                        .foregroundStyle(HMDesign.text2)
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        Button("Open iOS Settings") { UIApplication.shared.open(url) }
                    }
                }.hmRows()
            } else if badgeDisabled {
                Section {
                    Label("Badges are off in iOS Settings, so the app icon won't show unread chats.", systemImage: "app.badge")
                        .foregroundStyle(HMDesign.text2)
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        Button("Open iOS Settings") { UIApplication.shared.open(url) }
                    }
                }.hmRows()
            }
            if let prefs {
                Section {
                    toggle("Replies", "A chat's reply finished, wherever you sent it from", \.replies, prefs)
                    toggle("Failures", "A run stopped before it could finish", \.failures, prefs)
                    toggle("Approvals and questions", "Hermes is waiting on you. These break through Focus.", \.approvals, prefs)
                    toggle("Long tasks", "A background job, subagent or scheduled task finished", \.tasks, prefs)
                } footer: {
                    Text("Notifications come from your Mac, so they arrive whether or not the app is open. The chat you are reading never notifies. The app icon shows how many chats have news you haven't opened.").foregroundStyle(HMDesign.text2)
                }.hmRows()
            } else if let error {
                Section { Text(error).foregroundStyle(HMDesign.text2) }.hmRows()
            } else {
                Section { ProgressView() }.hmRows()
            }
        }
        .hmCanvas(tabEdge: .always)
        .navigationTitle("Notifications")
        .hmPageTitle()
        .task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            systemStatus = settings.authorizationStatus
            badgeDisabled = settings.authorizationStatus == .authorized && settings.badgeSetting == .disabled
            do { prefs = try await API.shared.pushPrefs() } catch { self.error = "Couldn't reach your Mac. Try again in a moment." }
        }
    }

    private func toggle(_ title: String, _ detail: String, _ key: WritableKeyPath<PushPrefs, Bool>, _ current: PushPrefs) -> some View {
        Toggle(isOn: Binding(get: { current[keyPath: key] }, set: { on in
            var next = current
            next[keyPath: key] = on
            prefs = next
            saveSeq &+= 1
            let seq = saveSeq
            Task {
                // The Mac's answer is what it will apply; ignore stale answers if another toggle ran since.
                let saved = try? await API.shared.setPushPrefs(next)
                guard seq == saveSeq else { return }
                prefs = saved ?? current
            }
        })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.footnote).foregroundStyle(HMDesign.text2)
            }
        }
    }
}

#if DEBUG
/// Screenshot QA (debug builds only): `-HMSettingsScroll accent` or `thinking` scrolls to that control at launch.
private struct SettingsScrollHook: ViewModifier {
    private let target = UserDefaults.standard.string(forKey: "HMSettingsScroll")

    func body(content: Content) -> some View {
        if let target {
            ScrollViewReader { proxy in
                content.task {
                    try? await Task.sleep(for: .milliseconds(700))
                    proxy.scrollTo("hm.settings." + target, anchor: .center)
                }
            }
        } else {
            content
        }
    }
}
#endif

/// A settings row: a small tinted icon tile, the title, and an optional value on the right (like iOS Settings).
struct SettingsRow: View {
    let title: String, symbol: String, tint: Color
    var value: String? = nil
    init(_ title: String, _ symbol: String, _ tint: Color, value: String? = nil) {
        self.title = title; self.symbol = symbol; self.tint = tint; self.value = value
    }
    var body: some View {
        HStack(spacing: 12) {
            // Thermocline has no tile: the plain rows on this page never had one, so the page had two left edges.
            if !HMTheme.isThermocline {
                Group {
                    if let icon = PrometheusIcon(symbol: symbol) {
                        Image.prometheus(icon).resizable().scaledToFit().frame(width: 19, height: 19)
                    } else {
                        Image(systemName: symbol).font(.system(size: 14, weight: .semibold))
                    }
                }
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(tint.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            Text(title).foregroundStyle(HMDesign.ink)
            Spacer(minLength: 8)
            if let value { Text(value).foregroundStyle(HMDesign.text2).lineLimit(1) }
        }
    }
}

/// Every gateway this phone knows: the current one, the others (tap to switch), and Add.
private struct GatewaysPage: View {
    @Environment(AppModel.self) private var app
    @Binding var addingGateway: Bool
    @Binding var gatewayError: String?
    @Binding var forgetting: URL?

    var body: some View {
        Form {
                Section {
                    if let current = API.shared.baseURL {
                        GatewayRow(name: SavedGateways.displayName(current), detail: current.absoluteString, isCurrent: true)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Current gateway, \(SavedGateways.displayName(current))")
                    }
                    ForEach(app.savedGateways.filter { $0 != API.shared.baseURL }, id: \.self) { url in
                        Button {
                            do { try app.switchGateway(url) } catch { gatewayError = error.localizedDescription }
                        } label: {
                            GatewayRow(name: SavedGateways.displayName(url), detail: url.absoluteString, isCurrent: false)
                        }
                        .accessibilityLabel("Switch to gateway \(SavedGateways.displayName(url))")
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("Remove", systemImage: "trash", role: .destructive) { forgetting = url }
                        }
                    }
                    Button("Add Gateway", systemImage: "plus") { addingGateway = true }
                    if let gatewayError { Label(gatewayError, systemImage: "exclamationmark.triangle.fill").hmProblem() }
                } header: {
                    HMHeader("Gateways")
                } footer: {
                    Text("Chats, files and approvals stay on the gateway you choose.").foregroundStyle(HMDesign.text2)
                }.hmRows()
        }
        .hmCanvas(tabEdge: .always)
        .navigationTitle("Gateways")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One saved gateway. `isCurrent` marks the origin this phone is signed in to now; the rest are
/// switchable rows, so chats, files and approvals move as a unit and never bleed between Macs.
private struct GatewayRow: View {
    let name: String
    let detail: String
    let isCurrent: Bool

    var body: some View {
        HStack(alignment: .top, spacing: HMDesign.medium) {
            PIcon(.mac)
                .foregroundStyle(isCurrent ? HMDesign.accent : HMDesign.text2)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: HMDesign.micro) {
                Text(name).font(HMDesign.rowTitle).foregroundStyle(HMDesign.ink)
                Text(detail).font(HMDesign.data).foregroundStyle(HMTheme.isThermocline ? HMDesign.link : HMDesign.text2)
                    .lineLimit(2).truncationMode(.middle)
                if isCurrent {
                    Label {
                        Text("Current")
                    } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(HMDesign.success)
                    }
                    .font(HMDesign.metadata.weight(.semibold)).foregroundStyle(HMDesign.ink)
                }
            }
        }
        .contentShape(Rectangle())
    }
}

/// Read-only list of the bots Hermes knows. Nothing here changes server settings.
private struct SettingsBotsList: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        List {
            if let e = app.loadError {
                VStack(alignment: .leading, spacing: HMDesign.small) {
                    Label(e, icon: .macOff).foregroundStyle(HMDesign.text2)
                    Button("Try again") { Task { await app.refreshBots() } }.hmTouchTarget()
                }
            }
            if app.botsLoaded && app.bots.isEmpty && app.loadError == nil {
                Text("This gateway reported no bots. Pull to refresh.").foregroundStyle(HMDesign.text2)
            } else if !app.botsLoaded && app.loadError == nil {
                HStack { Spacer(); ProgressView("Loading bots…"); Spacer() }.listRowBackground(Color.clear)
            }
            ForEach(app.bots) { bot in
                NavigationLink { BotDetailView(bot: bot) } label: { BotRow(bot: bot) }
                    .disabled(!bot.reachable)
            }.hmRows()
        }
        .hmCanvas(tabEdge: .always)
        .navigationTitle("Bots")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await app.refreshBots() }
    }
}

private struct DeviceAccessView: View {
    let capabilities: BridgeCapabilities
    @State private var devices: [DeviceGrant] = []
    @State private var offer: DevicePairCode?
    @State private var error: String?
    @State private var selected: DeviceGrant?
    @State private var busy = false

    var body: some View {
        Form {
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").hmProblem() }
            if capabilities.manageDevices {
                Section(header: HMHeader("Signed-in devices")) {
                    ForEach(devices) { device in
                        AdaptiveTitleRow {
                            VStack(alignment: .leading, spacing: HMDesign.micro) {
                                Text(device.name).font(HMDesign.rowTitle)
                                Text("Expires " + Date(timeIntervalSince1970: device.expires).formatted(date: .abbreviated, time: .omitted))
                                    .font(HMDesign.metadata).foregroundStyle(HMDesign.text2)
                            }
                        } trailing: {
                            if device.id == capabilities.deviceID {
                                Text("This phone").font(HMDesign.metadata).foregroundStyle(HMDesign.text2)
                            } else {
                                Button("Revoke", role: .destructive) { selected = device }
                                    .buttonStyle(.borderless).disabled(busy).hmTouchTarget()
                            }
                        }
                    }
                }.hmRows()
                Section {
                    Button("Create One-Time Pairing Code") {
                        Task {
                            busy = true
                            defer { busy = false }
                            do { offer = try await API.shared.pairingCode(); error = nil }
                            catch { self.error = error.localizedDescription }
                        }
                    }.disabled(busy)
                    if let offer {
                        Text(offer.code).font(.body.monospaced()).textSelection(.enabled)
                        Text("Expires at " + Date(timeIntervalSince1970: offer.expires).formatted(date: .omitted, time: .shortened))
                            .font(HMDesign.metadata).foregroundStyle(HMDesign.text2)
                    }
                } footer: { Text("A paired phone can access chats, tools and approvals on this bridge.").foregroundStyle(HMDesign.text2) }.hmRows()
            } else {
                Section {
                    Text("This phone has its own revocable sign-in. The bridge owner can manage devices on the host.")
                }.hmRows()
            }
        }
        .hmCanvas(tabEdge: .always)
        .navigationTitle("Device access")
        .hmPageTitle()
        .task { await reload() }
        .refreshable { await reload() }
        .confirmationDialog("Revoke this device’s access?", isPresented: Binding(
            get: { selected != nil }, set: { if !$0 { selected = nil } }
        ), titleVisibility: .visible, presenting: selected) { device in
            Button("Revoke " + device.name, role: .destructive) {
                Task {
                    busy = true
                    defer { busy = false }
                    do { try await API.shared.revokeDevice(device.id); await reload() }
                    catch { self.error = error.localizedDescription }
                }
            }
        }
    }

    private func reload() async {
        guard capabilities.manageDevices else { return }
        do { devices = try await API.shared.devices(); error = nil }
        catch { self.error = error.localizedDescription }
    }
}

/// Open a saved host directly, or explicitly search the unarchived history on every paired host.
struct GatewayDestinationsView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var input = ""
    @State private var search: Search?
    @State private var states: [URL: Outcome] = [:]
    @State private var error: String?

    private struct Search: Equatable {
        let id = UUID()
        let text: String
    }

    private enum Outcome {
        case matches(GatewayLogin, [SessionSummary])
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(app.savedGateways, id: \.self) { url in
                        Button {
                            do {
                                if url != API.shared.baseURL { try app.switchGateway(url) }
                                dismiss()
                            } catch { self.error = error.localizedDescription }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: HMDesign.micro) {
                                    Text(SavedGateways.displayName(url)).font(HMDesign.rowTitle)
                                    Text(url.absoluteString).font(HMDesign.data).foregroundStyle(HMTheme.isThermocline ? HMDesign.link : HMDesign.text2)
                                }
                                Spacer()
                                if url == API.shared.baseURL {
                                    Image(systemName: "checkmark").accessibilityLabel("Current gateway")
                                }
                            }
                        }
                    }
                    Button("Add gateway", systemImage: "plus") { adding = true }
                } header: { HMHeader("Switch gateway") } footer: { Text("Chats, files and approvals stay on the gateway you choose.").foregroundStyle(HMDesign.text2) }.hmRows()
                if app.savedGateways.count > 1 {
                    Section {
                        HStack {
                            TextField("Find a chat on any gateway", text: $input)
                                .submitLabel(.search).onSubmit(submit)
                                .onChange(of: input) { _, _ in search = nil; states.removeAll() }
                            Button("Search", action: submit)
                                .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    } footer: { Text("Search sends these words to each saved gateway.").foregroundStyle(HMDesign.text2) }.hmRows()
                    if search != nil {
                        ForEach(app.savedGateways, id: \.self) { url in
                            Section {
                                switch states[url] {
                                case .none:
                                    HStack { ProgressView().controlSize(.small); Text("Searching…") }
                                case .failed(let reason):
                                    Label(reason, systemImage: "exclamationmark.circle").foregroundStyle(HMDesign.text2)
                                case .matches(let login, let rows):
                                    if rows.isEmpty { Text("No matching chats").foregroundStyle(HMDesign.text2) }
                                    ForEach(rows, id: \.key) { row in
                                        Button {
                                            do { try app.openDestinationChat(row, on: login); dismiss() }
                                            catch { self.error = error.localizedDescription }
                                        } label: {
                                            VStack(alignment: .leading) {
                                                Text(row.displayTitle).lineLimit(2)
                                                Text(row.profile + " · " + row.sourceLabel).font(HMDesign.metadata).foregroundStyle(HMDesign.text2)
                                            }
                                        }
                                    }
                                }
                            } header: {
                                HMHeader(url.absoluteString.replacingOccurrences(of: "https://", with: ""), uppercase: false)
                            }.hmRows()
                        }
                    }
                }
                if let error { Label(error, systemImage: "exclamationmark.triangle.fill").hmProblem() }
            }
            .hmCanvas()
            .navigationTitle("Gateways")
            .hmPageTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $adding) { SignInView(adding: true) }
            .task(id: search) { if let search { await find(search) } }
        }
    }

    private func submit() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        error = nil
        states.removeAll()
        search = Search(text: text)
    }

    @MainActor private func find(_ request: Search) async {
        let client = API.shared
        await withTaskGroup(of: (URL, Outcome).self) { group in
            for url in app.savedGateways {
                guard let login = API.accounts.credential(url) else {
                    states[url] = .failed("Sign in again to search this gateway.")
                    continue
                }
                group.addTask {
                    do { return (url, .matches(login, try await client.searchDestination(login, text: request.text))) }
                    catch { return (url, .failed(error.localizedDescription)) }
                }
            }
            for await (url, state) in group {
                guard !Task.isCancelled, request == search, client === API.shared else { group.cancelAll(); return }
                states[url] = state
            }
        }
    }
}

/// Appearance: Theme (Thermocline or Classic), then that theme's own options. Every visual choice shows itself
/// in a small preview instead of a bare name, applies at once, and marks the current value.
struct AppearanceSection: View {
    @AppStorage(HMTheme.themeKey) private var themeRaw = HMThemeKind.thermocline.rawValue
    @AppStorage(HMTheme.modeKey) private var modeRaw = HMMode.system.rawValue
    @AppStorage(HMTheme.classicKey) private var classicRaw = HMThemeChoice.native.rawValue
    @AppStorage(HMTheme.accentKey) private var accentRaw = HMAccent.theme.rawValue
    @AppStorage(HMTheme.thermoclineAccentKey) private var thermoclineAccentRaw = Thermocline.Accent.crown.rawValue
    @AppStorage(HMGlass.key) private var glass = true
    @AppStorage(ThinkingStyle.key) private var thinkingRaw = ThinkingStyle.orbs.rawValue
    @AppStorage(ThinkingStyle.subagentKey) private var subagentSpriteRaw = "auto"
    @AppStorage(ThinkingWords.key) private var wordsRaw = ThinkingWords.playful.rawValue
    @AppStorage(ThinkingWords.streamKey) private var streamThinking = false
    @AppStorage(KawaiiFilter.key) private var kawaiiFaces = true
    @AppStorage(ChatIconStyle.key) private var iconRaw = ChatIconStyle.auto.rawValue
    @AppStorage(Thermocline.Palette.darkCanvasKey) private var darkCanvas = "black"
    @AppStorage(StatusPulse.key) private var pulse = true
    @Environment(\.dynamicTypeSize) private var typeSize

    private var isThermocline: Bool { themeRaw != HMThemeKind.classic.rawValue }

    var body: some View {
        Section(header: HMHeader("Appearance")) {
            let stack = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
            stack {
                ForEach(HMThemeKind.allCases) { themeCard($0) }
            }
            .padding(.vertical, 6)
            if isThermocline {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Mode").font(.subheadline)
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
                    layout { ForEach(HMMode.allCases) { modeTile($0) } }
                }
                .padding(.vertical, 4)
                // A segmented picker hides its own label; name it like Mode and Accent so Light users know what it sets.
                VStack(alignment: .leading, spacing: 8) {
                    Text("Dark canvas").font(.subheadline)
                    Picker("Dark canvas", selection: $darkCanvas) {
                        Text("Black").tag("black")
                        Text("Ash").tag("ash")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                .padding(.vertical, 4)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Accent").font(.subheadline)
                    let accessible = typeSize.isAccessibilitySize
                    let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: accessible ? 1 : 4)
                    LazyVGrid(columns: columns, spacing: 4) {
                        ForEach(Thermocline.Accent.allCases) { accent in
                            let layout = accessible ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 0))
                            Button { thermoclineAccentRaw = accent.rawValue } label: {
                                layout {
                                    AccentSwatch(accent: accent, selected: thermoclineAccentRaw == accent.rawValue)
                                    Text(accent.displayName).font(.caption2).foregroundStyle(HMDesign.ink)
                                }
                                .frame(maxWidth: .infinity, alignment: accessible ? .leading : .center)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(accent.displayName)
                            .accessibilityHint(accent.source)
                            .accessibilityAddTraits(thermoclineAccentRaw == accent.rawValue ? .isSelected : [])
                        }
                    }
                }
                .padding(.vertical, 4)
                .id("hm.settings.accent")
            } else {
                // Classic: Build 31's own looks, accents and Liquid Glass, unchanged.
                ForEach(HMThemeChoice.allCases) { theme in
                    Button { classicRaw = theme.rawValue } label: {
                        HStack(spacing: 12) {
                            classicSwatch(theme)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(theme.title).foregroundStyle(.primary)
                                Text(theme.detail).font(.caption).foregroundStyle(HMDesign.text2)
                            }
                            Spacer()
                            if classicRaw == theme.rawValue {
                                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(HMDesign.accent)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(classicRaw == theme.rawValue ? .isSelected : [])
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Accent").font(.subheadline)
                    HStack(spacing: 10) {
                        ForEach(HMAccent.allCases) { accent in
                            Button { accentRaw = accent.rawValue } label: {
                                Circle()
                                    .fill(accentFill(accent))
                                    .frame(width: 26, height: 26)
                                    .overlay(Circle().strokeBorder(Color(uiColor: HMTheme.classicUIColor(\.ink)).opacity(accentRaw == accent.rawValue ? 0.9 : 0), lineWidth: 2).padding(-4))
                                    .frame(width: 36, height: 36)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(accent.title + " accent")
                            .accessibilityAddTraits(accentRaw == accent.rawValue ? .isSelected : [])
                        }
                    }
                }
                .padding(.vertical, 4)
                if #available(iOS 26.0, *) {
                    Toggle(isOn: $glass) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Liquid Glass")
                            Text("Glass message box and controls. Off uses the theme's flat colors.").font(.caption).foregroundStyle(HMDesign.text2)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                }
            }
            // Classic keeps everything in one section, as it was.
            if !isThermocline { thinkingRows; listRows }
        }.hmRows()
        .sensoryFeedback(.selection, trigger: [themeRaw, modeRaw, classicRaw, accentRaw, thermoclineAccentRaw, thinkingRaw, iconRaw].joined(separator: "|"))
        if isThermocline {
            Section(header: HMHeader("Thinking")) { thinkingRows }.hmRows()
            Section(header: HMHeader("Chats and Status")) { listRows }.hmRows()
        }
    }

    @ViewBuilder private var thinkingRows: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text("Sprites").font(.subheadline).accessibilityAddTraits(.isHeader)
                let accessible = typeSize.isAccessibilitySize
                let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: accessible ? 1 : 4)
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(ThinkingStyle.allCases) { style in
                        let layout = accessible ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 6))
                        Button { thinkingRaw = style.rawValue } label: {
                            layout {
                                ThinkingIndicator(size: 18, style: style).frame(height: 24)
                                Text(style.title).font(.caption2).lineLimit(accessible ? nil : 1).minimumScaleFactor(0.8)
                                    .foregroundStyle(thinkingRaw == style.rawValue ? HMDesign.ink : HMDesign.text2)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: accessible ? .leading : .center)
                            .padding(.horizontal, accessible ? 12 : 4).padding(.vertical, 4)
                            .background(thinkingRaw == style.rawValue ? HMDesign.accent.opacity(0.14) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(thinkingRaw == style.rawValue ? HMDesign.accent : HMDesign.separator, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(style.title + " sprite")
                        .accessibilityAddTraits(thinkingRaw == style.rawValue ? .isSelected : [])
                    }
                }
            }
            .padding(.vertical, 4)
            .id("hm.settings.thinking")
            Picker(selection: $subagentSpriteRaw) {
                let main = ThinkingStyle(rawValue: thinkingRaw) ?? .orbs
                Text("Match: " + ThinkingStyle.forSubagents(main: main, choice: "auto").title).tag("auto")
                ForEach(ThinkingStyle.allCases) { Text($0.title).tag($0.rawValue) }
            } label: {
                HStack(spacing: 8) {
                    ThinkingIndicator(size: 14, style: ThinkingStyle.forSubagents(main: ThinkingStyle(rawValue: thinkingRaw) ?? .orbs,
                                                                                 choice: subagentSpriteRaw))
                    Text("Subagents")
                }
            }
            Picker("While Hermes works", selection: $wordsRaw) {
                ForEach(ThinkingWords.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Toggle("Stream Hermes's thinking", isOn: $streamThinking)
            Toggle(isOn: $kawaiiFaces) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Kawaii faces")
                    Text("The little faces Hermes adds to its thinking lines.")
                        .font(.caption).foregroundStyle(HMDesign.text2)
                }
            }
    }

    @ViewBuilder private var listRows: some View {
            Picker("Chat icons", selection: $iconRaw) {
                ForEach(ChatIconStyle.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Toggle("Heartbeat strip on Status", isOn: $pulse)
    }

    private func themeCard(_ kind: HMThemeKind) -> some View {
        let selected = (kind == .thermocline) == isThermocline
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button { themeRaw = kind.rawValue } label: {
            VStack(alignment: .leading, spacing: 8) {
                ThemePreview(kind: kind)
                    .frame(height: 78)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(selected ? HMDesign.accent : HMDesign.separator, lineWidth: selected ? 2 : 0.5))
                HStack(spacing: 4) {
                    Text(kind.title).font(.subheadline.weight(.semibold)).foregroundStyle(HMDesign.ink)
                    Spacer(minLength: 0)
                    if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(HMDesign.accent).accessibilityHidden(true) }
                }
                Text(kind.detail).font(.caption).foregroundStyle(HMDesign.text2).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(kind.title) theme. \(kind.detail)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func modeTile(_ mode: HMMode) -> some View {
        let selected = modeRaw == mode.rawValue
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Button { modeRaw = mode.rawValue } label: {
            VStack(spacing: 6) {
                ModePreview(mode: mode)
                    .frame(height: 46)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(selected ? HMDesign.accent : HMDesign.separator, lineWidth: selected ? 2 : 0.5))
                Text(mode.title).font(.caption.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? HMDesign.ink : HMDesign.text2).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode.title + " mode")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func accentFill(_ accent: HMAccent) -> Color {
        guard let pair = accent.hex else { return HMTheme.classicColor(\.accent) }
        return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: pair.1) : UIColor(hex: pair.0) })
    }

    private func classicSwatch(_ theme: HMThemeChoice) -> some View {
        let palette: HMPalette = switch theme {
        case .paper: .paper
        case .oled: .oled
        case .phosphor: .phosphor
        case .ink: .ink
        default: .ash
        }
        return ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 8).fill(theme == .native ? Color(uiColor: .systemGroupedBackground) : Color(uiColor: UIColor(hex: palette.canvas)))
            RoundedRectangle(cornerRadius: 4).fill(Color(uiColor: UIColor(hex: palette.surface))).frame(width: 22, height: 12).padding(5)
            Circle().fill(theme == .native ? Color.accentColor : Color(uiColor: UIColor(hex: palette.accent))).frame(width: 7, height: 7).padding(3)
        }
        .overlay(alignment: .trailing) {
            // Auto: night on the left, day on the right.
            if theme == .system {
                GeometryReader { g in
                    Color(uiColor: UIColor(hex: HMPalette.paper.canvas)).frame(width: g.size.width / 2)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .frame(width: 40, height: 40)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(uiColor: HMTheme.classicUIColor(\.separator)), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }
}

/// A theme in miniature: its canvas, a card with two lines of text and an outgoing bubble.
private struct ThemePreview: View {
    let kind: HMThemeKind

    var body: some View {
        ZStack(alignment: .topLeading) {
            if kind == .thermocline {
                // Held still: a list row never runs the canvas timeline.
                HMDepthField(animated: false)
                VStack(alignment: .leading, spacing: 5) {
                    Capsule().fill(Thermocline.text.opacity(0.75)).frame(width: 44, height: 4)
                    Capsule().fill(Thermocline.text3.opacity(0.6)).frame(width: 30, height: 3)
                }
                .padding(8)
                .frame(width: 70, alignment: .leading)
                .hmGlass(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .padding(10)
                Capsule().fill(HMTheme.thermoclineAccent.fill).frame(width: 34, height: 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(10)
            } else {
                HMTheme.classicChoice == .native ? Color(uiColor: .systemGroupedBackground) : HMTheme.classicColor(\.canvas)
                VStack(alignment: .leading, spacing: 5) {
                    Capsule().fill(Color(uiColor: HMTheme.classicUIColor(\.ink)).opacity(0.75)).frame(width: 44, height: 4)
                    Capsule().fill(Color(uiColor: .secondaryLabel)).frame(width: 30, height: 3)
                }
                .padding(8)
                .frame(width: 70, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .padding(10)
                Capsule().fill(HMTheme.classicChoice == .native ? HMTheme.nativeAccent : HMTheme.classicColor(\.accent)).frame(width: 34, height: 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(10)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Thermocline in one mode: paper or ink with a card and a lead dot. Match iPhone shows both, split.
private struct ModePreview: View {
    let mode: HMMode

    var body: some View {
        Group {
            switch mode {
            case .light: scene.environment(\.colorScheme, .light)
            case .dark: scene.environment(\.colorScheme, .dark)
            case .system:
                ZStack {
                    scene.environment(\.colorScheme, .light)
                    scene.environment(\.colorScheme, .dark)
                        .mask {
                            GeometryReader { geometry in
                                let w = geometry.size.width, h = geometry.size.height
                                Path { p in
                                    p.move(to: CGPoint(x: w * 0.68, y: 0))
                                    p.addLine(to: CGPoint(x: w, y: 0))
                                    p.addLine(to: CGPoint(x: w, y: h))
                                    p.addLine(to: CGPoint(x: w * 0.32, y: h))
                                    p.closeSubpath()
                                }
                            }
                        }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private var scene: some View {
        ZStack(alignment: .bottomLeading) {
            Thermocline.bg
            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(HMDesign.card)
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Thermocline.line, lineWidth: 0.5))
                .frame(width: 38, height: 18).padding(8)
            Circle().fill(HMTheme.thermoclineAccent.fill).frame(width: 9, height: 9)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(8)
        }
    }
}

/// Settings' connection card: which Mac this phone uses, and whether it answers. The dot never speaks alone:
/// a gateway that is not answering says so in words, and VoiceOver hears the state either way.
private struct GatewayCardLabel: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The dot grows with the line it sits in and stays centered on its capitals.
    @ScaledMetric(relativeTo: .subheadline) private var dot: CGFloat = 8
    @ScaledMetric(relativeTo: .subheadline) private var lift: CGFloat = 1.5

    var body: some View {
        // `health` keeps its last good value when the Mac stops answering. Classic reads it as it always did.
        let ok = HMTheme.isThermocline && app.healthFailure != nil ? false : app.health?.ok
        let name = API.shared.baseURL.map(SavedGateways.displayName) ?? "Not connected"
        let state = ok == true ? nil : HMTheme.isThermocline && app.needsLogin ? "Sign in again" : ok == false ? "Not responding" : "Checking"
        let detail = [state, app.health?.version.map { "Hermes\u{00A0}" + $0 },
                      app.savedGateways.count > 1 ? "\(app.savedGateways.count) gateways" : nil].compactMap { $0 }
        HStack(spacing: 14) {
            // The Mac tile steps aside at accessibility sizes so the name and state keep the width.
            if !typeSize.isAccessibilitySize {
                ZStack {
                    // Solid while the Mac answers, plain while it does not. The words beside it say which.
                    let solid = HMTheme.isThermocline
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(solid ? (ok == true ? HMDesign.accentFill : Thermocline.surface3) : HMDesign.accent.opacity(0.16))
                    PIcon(.mac, relativeTo: .title3)
                        .foregroundStyle(solid ? (ok == true ? HMDesign.bubbleText : HMDesign.text2) : HMDesign.accent)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline)
                // The dot is part of the line, so it stays on the first line's center however the text wraps.
                (Text(Image(systemName: "circle.fill")).font(.system(size: dot)).foregroundStyle(ok == true ? HMDesign.success : HMDesign.caution)
                    .baselineOffset(lift)
                 + Text("\u{2002}" + detail.joined(separator: " · ")).font(.subheadline).foregroundStyle(HMDesign.text2))
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([name, ok == true ? "Connected" : nil] + detail).compactMap { $0 }.joined(separator: ", "))
    }
}
