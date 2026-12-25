import AppIntents
import Foundation

// Shortcuts, Siri and Spotlight. Every intent here opens the app or reads what this phone already knows; none of
// them sends a message. "Talk to Hermes" (StandbyIntents.swift) turns voice mode on, and he does the talking. "Ask Hermes" puts the words in a new chat's composer, and the person sends from there, so the
// composer's own checks apply exactly as they do to typed messages.

/// A recent chat, as the widget snapshot lists it.
struct ChatEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Hermes Chat")
    static let defaultQuery = ChatQuery()

    /// "profile/session".
    let id: String
    let title: String
    let bot: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(bot)")
    }

    init(_ chat: WidgetSnapshot.Chat) {
        id = chat.id
        title = chat.title
        bot = chat.bot
    }

    var link: URL? {
        guard let slash = id.firstIndex(of: "/") else { return nil }
        return AgentLinks.chat(profile: String(id[..<slash]), session: String(id[id.index(after: slash)...]))
    }
}

struct ChatQuery: EntityStringQuery {
    private var chats: [WidgetSnapshot.Chat] {
        guard let snapshot = AgentSurfaceGroup.store?.read(), snapshot.gateway != .signedOut else { return [] }
        return snapshot.chats
    }

    func entities(for identifiers: [ChatEntity.ID]) async throws -> [ChatEntity] {
        let wanted = Set(identifiers)
        return chats.filter { wanted.contains($0.id) }.map(ChatEntity.init)
    }

    func entities(matching string: String) async throws -> [ChatEntity] {
        let needle = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return chats.map(ChatEntity.init) }
        return chats.filter { $0.title.localizedCaseInsensitiveContains(needle) || $0.bot.localizedCaseInsensitiveContains(needle) }
            .map(ChatEntity.init)
    }

    func suggestedEntities() async throws -> [ChatEntity] { chats.map(ChatEntity.init) }
}

struct OpenChatIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Hermes Chat"
    static let description = IntentDescription("Open one of your recent Hermes chats in Prometheus.")
    static let openAppWhenRun = true

    @Parameter(title: "Chat", requestValueDialog: "Which chat?")
    var chat: ChatEntity

    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$chat)") }

    init() {}
    init(chat: ChatEntity) { self.chat = chat }

    func perform() async throws -> some IntentResult {
        await AgentIntentHandlers.open(chat.link ?? AgentLinks.open)
        return .result()
    }
}

/// "Ask Hermes": opens a new chat with the words in its composer. Nothing is sent until the person taps Send.
struct AskHermesIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Hermes"
    static let description = IntentDescription(
        "Start a new message to Hermes. Prometheus opens with your words in the composer, ready to send.")
    static let openAppWhenRun = true

    @Parameter(title: "Message", inputOptions: String.IntentInputOptions(multiline: true), requestValueDialog: "What should Hermes do?")
    var message: String

    static var parameterSummary: some ParameterSummary { Summary("Ask Hermes \(\.$message)") }

    init() {}

    func perform() async throws -> some IntentResult {
        let bot = AgentSurfaceGroup.store?.read()?.defaultBot
        await AgentIntentHandlers.open(AgentLinks.newChat(profile: bot, text: message))
        return .result()
    }
}

/// "Check Hermes": answers from the phone without opening the app. Signed in to a real gateway, it asks the bridge's
/// health route once (the same check the app makes every 15 seconds); otherwise it reports what the app last saw.
struct CheckAgentStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Check Hermes Status"
    static let description = IntentDescription("Hear whether your Hermes gateway is online and which chats are working.")

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let snapshot = AgentSurfaceGroup.store?.read()
        var gateway = snapshot?.gateway ?? .signedOut
        let api = API.shared
        if !DemoMode.isOn, api.isSignedIn {
            gateway = await Self.liveReading(api) ?? gateway
        }
        let text = AgentStatusSpeech.sentence(gateway: gateway, snapshot: snapshot)
        return .result(value: text, dialog: IntentDialog(stringLiteral: text))
    }

    private static func liveReading(_ api: API) async -> WidgetSnapshot.Gateway? {
        await withTaskGroup(of: WidgetSnapshot.Gateway?.self) { group in
            group.addTask {
                do {
                    let health = try await api.health()
                    return .reading(signedIn: true, checked: true, needsLogin: false, failed: false, phase: health.phase,
                                    ok: health.ok, gatewayState: health.gatewayState)
                } catch APIError.http(401, _) {
                    return .signIn
                } catch {
                    return .unreachable
                }
            }
            group.addTask { try? await Task.sleep(for: .seconds(6)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

struct PrometheusShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskHermesIntent(), phrases: [
            "Ask Hermes in \(.applicationName)",
            "New message to Hermes in \(.applicationName)",
        ], shortTitle: "Ask Hermes", systemImageName: "square.and.pencil")
        AppShortcut(intent: TalkToHermesIntent(), phrases: [
            "Talk to Hermes in \(.applicationName)",
            "Start talking in \(.applicationName)",
        ], shortTitle: "Talk to Hermes", systemImageName: "waveform")
        AppShortcut(intent: CheckAgentStatusIntent(), phrases: [
            "Check Hermes in \(.applicationName)",
            "Is Hermes online in \(.applicationName)",
        ], shortTitle: "Hermes Status", systemImageName: "waveform.path.ecg")
        AppShortcut(intent: OpenChatIntent(), phrases: [
            "Open \(\.$chat) in \(.applicationName)",
            "Open a Hermes chat in \(.applicationName)",
        ], shortTitle: "Open Chat", systemImageName: "bubble.left.and.bubble.right")
        AppShortcut(intent: NewChatIntent(), phrases: [
            "New chat in \(.applicationName)",
        ], shortTitle: "New Chat", systemImageName: "plus.bubble")
    }
}
