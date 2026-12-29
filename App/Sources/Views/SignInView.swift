import SwiftUI
import UIKit

struct SignInView: View {
    @Environment(AppModel.self) private var app
    let adding: Bool
    @State private var server: String
    init(adding: Bool = false) {
        self.adding = adding
        _server = State(initialValue: adding ? "" : UserDefaults.standard.string(forKey: "server") ?? "")
    }
    private var peerOrigin: URL? { adding ? SavedGateways.peerOrigin(server, relativeTo: API.shared.baseURL) : nil }
    @State private var username = ""
    @State private var password = ""
    @State private var pairing = false
    @State private var code = ""
    @State private var busy = false
    @State private var error: String?
    /// Agreed once to the data-flow notice (App Review 5.1.2(i): say where data goes, and ask first).
    @AppStorage("hm.dataConsent") private var consented = false
    @State private var askingConsent = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var focus: Field?
    private enum Field { case server, user, pass }

    private var canSignIn: Bool {
        !busy && !server.isEmpty && (pairing ? !code.isEmpty : !username.isEmpty && !password.isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: HMDesign.small) {
                        let line = adding ? "Add a Hermes gateway." : "Sign in to your Hermes gateway."
                        if HMTheme.isThermocline {
                            HStack(spacing: 10) {
                                GodfireMark().frame(width: 34).accessibilityHidden(true)
                                Text(line).font(.callout.weight(.semibold)).foregroundStyle(HMDesign.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text("Prometheus").hmStatement(44).accessibilityAddTraits(.isHeader)
                        } else {
                            HStack(spacing: HMDesign.small) {
                                GodfireMark().frame(width: 44).accessibilityHidden(true)
                                Text("Prometheus").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                            }
                            Text(line).font(.subheadline).foregroundStyle(HMDesign.text2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, HMDesign.small)
                    .listRowBackground(Color.clear)
                }
                if !adding && !app.savedGateways.isEmpty {
                    Section(header: HMHeader("Saved gateways")) {
                        ForEach(app.savedGateways, id: \.self) { gateway in
                            Button {
                                do { try app.switchGateway(gateway) } catch { self.error = error.localizedDescription }
                            } label: {
                                VStack(alignment: .leading, spacing: HMDesign.micro) {
                                    Text(SavedGateways.displayName(gateway)).font(HMDesign.rowTitle)
                                    Text(gateway.absoluteString).font(HMDesign.data)
                                        .foregroundStyle(HMTheme.isThermocline ? HMDesign.link : HMDesign.text2)
                                        .lineLimit(2).truncationMode(.middle)
                                }
                                .hmTouchTarget()
                            }
                        }
                    }.hmRows()
                }
                Section {
                    TextField("Server address", text: $server, prompt: Text("https://your-server.tailnet.ts.net:10001")
                        .foregroundStyle(HMTheme.isThermocline ? HMDesign.text3 : HMDesign.text2))
                        .font(HMTheme.isThermocline ? HMType.data : .body)
                        .keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().focused($focus, equals: .server)
                        .accessibilityLabel("Server address")
                        .submitLabel(.next).onSubmit { focus = .user }
                } header: { HMHeader("Server") } footer: { Group {
                    if let peerOrigin {
                        Text("Connect to ") + Text(peerOrigin.absoluteString).foregroundColor(HMTheme.isThermocline ? HMDesign.link : HMDesign.text2)
                    } else if adding, SavedGateways.peerOrigin("peer", relativeTo: API.shared.baseURL) != nil {
                        Text("Enter a machine name on this tailnet or a full HTTPS address.")
                    } else {
                        Text("Use your Hermes bridge’s HTTPS address. Keep Tailscale connected.")
                    }
                }.foregroundStyle(HMDesign.text2) }.hmRows()
                Section {
                    methodPicker
                    if pairing {
                        SecureField("One-time code", text: $code, prompt: Text("One-time code").foregroundStyle(HMDesign.text2))
                            .accessibilityLabel("One-time code")
                            .textContentType(.oneTimeCode).autocorrectionDisabled().textInputAutocapitalization(.never)
                            .submitLabel(.go).onSubmit { Task { await signIn() } }
                    } else {
                        TextField("Username", text: $username, prompt: Text("Username").foregroundStyle(HMDesign.text2))
                            .accessibilityLabel("Username")
                            .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($focus, equals: .user).submitLabel(.next).onSubmit { focus = .pass }
                        SecureField("Password", text: $password, prompt: Text("Password").foregroundStyle(HMDesign.text2))
                            .accessibilityLabel("Password")
                            .textContentType(.password).focused($focus, equals: .pass)
                            .submitLabel(.go).onSubmit { Task { await signIn() } }
                    }
                } header: { HMHeader("Account") } footer: {
                    Text(pairing ? "Use a code from the host or a signed-in owner device. It expires in five minutes."
                                 : "Use your Hermes dashboard login. Google sign-in is for Tailscale.").foregroundStyle(HMDesign.text2)
                }.hmRows()
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle.fill").hmProblem() }.hmRows()
                }
                Section {
                    Button {
                        Task { await signIn() }
                    } label: {
                        Group {
                            if busy { ProgressView(pairing ? "Pairing…" : "Signing in…") } else { Text("Sign In").font(.headline) }
                        }
                        .frame(maxWidth: .infinity, minHeight: HMDesign.touch)
                    }
                    .accessibilityLabel(busy ? (pairing ? "Pairing" : "Signing in") : "Sign In")
                    .hmButton(.primary)
                    .disabled(!canSignIn)
                }
                .listRowBackground(HMTheme.isThermocline ? Color.clear : nil)
                .listRowInsets(HMTheme.isThermocline ? EdgeInsets() : nil)
                if !adding {
                    Section {
                        Button {
                            app.enterSample()
                        } label: {
                            Label("Explore a Sample", systemImage: "sparkles.rectangle.stack")
                                .frame(maxWidth: .infinity, minHeight: HMDesign.touch)
                        }
                        .accessibilityHint("Opens sample chats on this iPhone. Nothing is sent anywhere.")
                    } footer: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("No Mac with Hermes yet? Look around with sample chats. They stay on this iPhone and nothing is sent anywhere.").foregroundStyle(HMDesign.text2)
                            Link("Privacy Policy", destination: Legal.privacy)
                        }
                    }.hmRows()
                }
            }
            .alert("Where your messages go", isPresented: $askingConsent) {
                Button("Agree and Continue") { consented = true; Task { await signIn() } }
                Button("Don't Agree", role: .cancel) {}
            } message: {
                Text(Legal.dataFlow)
            }
            .hmCanvas()
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(busy)
        }
    }

    @ViewBuilder private var methodPicker: some View {
        if typeSize.isAccessibilitySize {
            Picker("Sign-in method", selection: $pairing) {
                Text("Password").tag(false)
                Text("Pairing code").tag(true)
            }.pickerStyle(.menu)
        } else {
            Picker("Sign-in method", selection: $pairing) {
                Text("Password").tag(false)
                Text("Pairing code").tag(true)
            }.pickerStyle(.segmented)
        }
    }

    private func signIn() async {
        guard canSignIn else { return }
        guard consented else { askingConsent = true; return }
        var s = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard !busy, let parsed = peerOrigin ?? URL(string: s), let url = SavedGateways.origin(parsed), let scheme = url.scheme else { error = "That address doesn't look right."; return }
        busy = true
        defer { busy = false }
        let client = API.shared
        do {
            let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host?.lowercased() ?? "")
            guard scheme == "https" || local else {
                error = "Use the HTTPS address of your bridge."
                return
            }
            let login: GatewayLogin
            if pairing {
                login = try await client.pair(server: url, code: code.trimmingCharacters(in: .whitespacesAndNewlines),
                                          device: UIDevice.current.name)
                code = ""
            } else {
                login = try await client.signIn(server: url, username: username, password: password, device: UIDevice.current.name)
            }
            guard !Task.isCancelled, client === API.shared else { return }
            try app.connect(login)
            password = ""
            UINotificationFeedbackGenerator().notificationOccurred(.success)

        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            self.error = error.localizedDescription
        }
    }
}

/// The app's privacy facts in one place, shown before the first sign-in and in Settings.
enum Legal {
    static let privacy = URL(string: "https://github.com/afahmi1/hermes-mobile/blob/main/PRIVACY.md")!
    static let support = URL(string: "https://github.com/afahmi1/hermes-mobile/issues")!

    static let dataFlow = """
    What is sent: your messages, the chat's history, and photos, videos, files and voice recordings you attach.

    Who receives it: first your Hermes Agent on your own computer, then the outside AI provider Hermes is set to use (for example Anthropic, OpenAI, Google or OpenRouter), which processes it to write replies. Before a chat's first message goes to a provider, Prometheus names that provider and asks you again.

    If you allow notifications and your gateway uses the hosted relay, your device's push identifier is shared with the relay to receive encrypted previews. Prometheus has no server that stores your chats and collects no analytics. You can withdraw permission in Settings > Privacy.
    """
}
