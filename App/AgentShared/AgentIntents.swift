import AppIntents
import Foundation

/// Intents the widget extension's buttons refer to. The system runs them in the app, which installs the handlers
/// at launch (AgentActivities.swift). The extension compiles the same types and never installs a handler, so a
/// run that somehow lands there fails loudly instead of pretending it worked.
@MainActor
enum AgentIntentHandlers {
    struct ApprovalAnswer: Sendable {
        var account: String
        var profile: String
        var runId: String
        var requestId: String
        var generation: Int?
        var approve: Bool
    }

    static var answerApproval: (@MainActor (ApprovalAnswer) async throws -> Void)?

    /// Opens a `prometheus://` link in the app. Links that arrive before the app's window is ready wait here.
    static var router: (@MainActor (URL) -> Void)? {
        didSet {
            guard let router, let pending = pendingLink else { return }
            pendingLink = nil
            router(pending)
        }
    }
    private static var pendingLink: URL?

    static func open(_ url: URL) {
        if let router { router(url) } else { pendingLink = url }
    }
}

enum AgentIntentError: Error, CustomLocalizedStringResourceConvertible {
    case unavailable
    case otherGateway

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .unavailable: return "Open Prometheus to answer this approval."
        case .otherGateway: return "This approval came from another gateway. Open Prometheus to answer it."
        }
    }
}

/// Approve once or deny from the Live Activity. An approval runs a command on the person's computer, so iOS asks
/// for Face ID, Touch ID or the passcode before `perform` runs, even from the Lock Screen.
struct AnswerApprovalIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Answer Hermes Approval"
    static let description = IntentDescription("Approve once or deny a command Hermes is waiting to run on your computer.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    static let isDiscoverable = false

    @Parameter(title: "Account") var account: String
    @Parameter(title: "Bot") var profile: String
    @Parameter(title: "Run") var runId: String
    @Parameter(title: "Request") var requestId: String
    @Parameter(title: "Generation") var generation: Int?
    @Parameter(title: "Approve") var approve: Bool

    init() {}

    init(account: String, profile: String, approval: AgentActivityAttributes.Approval, approve: Bool) {
        self.account = account
        self.profile = profile
        self.runId = approval.runId
        self.requestId = approval.requestId
        self.generation = approval.generation
        self.approve = approve
    }

    func perform() async throws -> some IntentResult {
        let answer = AgentIntentHandlers.ApprovalAnswer(account: account, profile: profile, runId: runId,
                                                        requestId: requestId, generation: generation, approve: approve)
        guard let handler = await AgentIntentHandlers.answerApproval else { throw AgentIntentError.unavailable }
        try await handler(answer)
        return .result()
    }
}

/// "New chat": opens Prometheus on an empty composer for the first bot. Used by the Control Center control and
/// Shortcuts. Nothing is sent: the person writes and sends from the composer.
struct NewChatIntent: AppIntent {
    static let title: LocalizedStringResource = "New Hermes Chat"
    static let description = IntentDescription("Open Prometheus on a new chat with Hermes.")
    static let openAppWhenRun = true

    init() {}

    func perform() async throws -> some IntentResult {
        await AgentIntentHandlers.open(AgentLinks.newChat())
        return .result()
    }
}
