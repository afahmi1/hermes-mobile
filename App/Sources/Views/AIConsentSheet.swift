import SwiftUI
import UIKit

/// The permission question for sharing chat content with a named AI provider. See `AIConsent`.
struct AIConsentSheet: View {
    let request: AIConsentRequest
    let close: () -> Void

    private var title: String { "Allow Prometheus to send your chats to \(request.namesSentence)?" }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: HMDesign.section) {
                    VStack(alignment: .leading, spacing: HMDesign.small) {
                        Image(systemName: "hand.raised.fill").font(.largeTitle).foregroundStyle(HMDesign.accent)
                            .accessibilityHidden(true)
                        Text(title).font(.title2.bold()).foregroundStyle(HMDesign.ink)
                            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                        Text("Your Hermes Agent uses an outside AI service to write its replies. Prometheus asks before anything you send in a chat goes there.")
                            .font(.subheadline).foregroundStyle(HMDesign.text2).fixedSize(horizontal: false, vertical: true)
                    }
                    if request.sample {
                        Label("Sample Mode: nothing is sent. This is the same question you will see with your own agent.",
                              systemImage: "sparkles.rectangle.stack")
                            .font(.footnote).foregroundStyle(HMDesign.ink)
                            .padding(HMDesign.medium).frame(maxWidth: .infinity, alignment: .leading)
                            .background(HMDesign.selectedFill, in: RoundedRectangle(cornerRadius: HMDesign.panelRadius))
                    }
                    section("What is sent", icon: "doc.text") {
                        bullet("Messages you write or dictate, and the chat's earlier messages and replies")
                        bullet("Photos, videos, files and voice recordings you attach")
                        bullet("Project instructions and reference files you add to a message")
                        bullet("Anything your agent reads on your computer to answer, such as files or command output")
                    }
                    section("Who receives it", icon: "arrow.right.circle") {
                        bullet("Your Hermes Agent, on your own computer, receives it first.")
                        if let primary = request.primary {
                            bullet(primary.isUnknown
                                   ? "Then the AI provider set up in Hermes, which writes the reply. Check which one in Settings > Model switching."
                                   : "Then \(primary.name), the AI provider this chat uses, which processes it to write the reply.")
                        }
                        if !request.switching.isEmpty {
                            bullet("This chat is switching to \(AIConsent.list(request.switching.map(\.name))), which then receives it instead.")
                        }
                        if !request.fallbacks.isEmpty {
                            bullet("If \(request.primary?.name ?? "it") can't answer, Hermes may use \(AIConsent.list(request.fallbacks.map(\.name))) instead.")
                        }
                        bullet("Each provider handles the data under its own privacy policy and terms.")
                    }
                    section("What Prometheus doesn't do", icon: "lock") {
                        bullet("Prometheus has no server that stores your chats, and collects no analytics.")
                        bullet("You choose the provider in Hermes. If a chat switches to a provider you haven't allowed, Prometheus asks again.")
                        bullet("You can withdraw this in Settings > Privacy at any time.")
                    }
                    Link("Read the Privacy Policy", destination: Legal.privacy).font(.subheadline.weight(.semibold))
                }
                .padding(HMDesign.gutter)
                .frame(maxWidth: 560, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: HMDesign.small) {
                    Button { answer(true) } label: {
                        Text("Allow").font(.headline).frame(maxWidth: .infinity, minHeight: HMDesign.touch)
                    }
                    .hmButton(.primary)
                    .accessibilityHint("Sends this chat to \(request.namesSentence)")
                    Button { answer(false) } label: {
                        Text("Don't Allow").frame(maxWidth: .infinity, minHeight: HMDesign.touch)
                    }
                    .accessibilityHint("Nothing is sent. Your message stays in the message box.")
                }
                .padding(.horizontal, HMDesign.gutter).padding(.vertical, HMDesign.small)
                .background(HMDesign.bar)
            }
            .hmCanvas()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .principal) { Text("AI data sharing").font(.headline) } }
        }
        .tint(HMDesign.accent)
        .preferredColorScheme(HMTheme.scheme)
    }

    private func answer(_ allowed: Bool) {
        UISelectionFeedbackGenerator().selectionChanged()
        request.resolve(allowed)
        close()
    }

    private func section<Content: View>(_ title: String, icon: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: HMDesign.small) {
            Label(title, systemImage: icon).font(.headline).foregroundStyle(HMDesign.ink).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 6) { content() }
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: HMDesign.small) {
            Text("•").foregroundStyle(HMDesign.text3).accessibilityHidden(true)
            Text(text).font(.subheadline).foregroundStyle(HMDesign.text2).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Shows the question over whatever is on screen, including sheets and full-screen covers, so a send from
/// any of them can ask. Returns false when the app has no active screen (a reply sent from a notification
/// in the background): the send then waits in the message box instead.
@MainActor
enum AIConsentPresenter {
    static func install() {
        AIConsent.shared.presenter = { present($0) }
    }

    static func present(_ request: AIConsentRequest) -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }),
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
              var top = window.rootViewController else { return false }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        weak var host: UIViewController?
        let controller = UIHostingController(rootView: AIConsentSheet(request: request) { host?.dismiss(animated: true) })
        host = controller
        controller.modalPresentationStyle = .pageSheet
        controller.isModalInPresentation = true  // an explicit Allow or Don't Allow, never a swipe
        if let sheet = controller.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = false
        }
        top.present(controller, animated: true)
        return true
    }
}

/// Settings > Privacy: which AI providers this person allowed, and a way to take it back.
struct AIPrivacySection: View {
    @Environment(AppModel.self) private var app
    @State private var confirming = false
    private var consent: AIConsent { AIConsent.shared }

    private var catalog: ModelCatalog? {
        app.catalogScope("default").flatMap { app.catalogStore.state($0).catalog }
    }

    var body: some View {
        let _ = consent.revision
        let names = consent.allowedNames(catalog: catalog)
        Section {
            SettingsRow("AI providers allowed", "hand.raised.fill", .orange,
                        value: names.isEmpty ? "None yet" : AIConsent.list(names))
                .accessibilityHint("Providers that may receive what you send in chats")
            Link("Privacy Policy", destination: Legal.privacy)
            if !names.isEmpty || !consent.allowed(sample: true).isEmpty {
                Button("Withdraw AI Permission", role: .destructive) { confirming = true }
            }
        } header: { HMHeader("Privacy") } footer: {
            Text("Before a chat's message goes to an AI provider, Prometheus names it and asks. Withdrawing means you are asked again before the next message is sent.").foregroundStyle(HMDesign.text2)
        }
        .hmRows()
        .confirmationDialog("Withdraw permission for every AI provider?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Withdraw", role: .destructive) { consent.withdrawAll() }
        } message: {
            Text("Nothing more is sent until you allow a provider again. Your chats stay on your computer.")
        }
    }
}
