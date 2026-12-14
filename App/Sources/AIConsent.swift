import Foundation
import Observation

/// Permission to share chat content with a named AI provider (App Review 5.1.1(i) and 5.1.2(i)).
///
/// Before anything from a chat reaches an AI service, the person sees what is sent, who receives it
/// (the provider Hermes will use for that chat, by name, plus any fallbacks), and says yes or no.
/// A yes is remembered per provider, so switching a chat to a provider they have not allowed asks again.
/// Sample Mode keeps its own answers: nothing is sent there, and a real gateway always asks for real.
///
/// The question itself is shown by the app (`presenter`). With no presenter, nothing can be asked, so
/// nothing is sent: the gate fails closed.

/// Someone who receives chat content: an AI provider Hermes is set to use.
struct AIRecipient: Hashable, Identifiable, Sendable {
    let slug: String
    let name: String
    /// True for a provider Hermes only uses when the chat's main provider cannot answer.
    let isFallback: Bool
    var id: String { slug }

    /// The provider is not known yet (bots not loaded): named generically, asked again once known.
    static let unknownSlug = "?"
    var isUnknown: Bool { slug == Self.unknownSlug }
}

/// One open question to the person. `resolve` may be called more than once; only the first answer counts.
@MainActor
final class AIConsentRequest: Identifiable {
    let id = UUID()
    let recipients: [AIRecipient]
    let sample: Bool
    private var answer: ((Bool) -> Void)?

    init(recipients: [AIRecipient], sample: Bool, answer: @escaping (Bool) -> Void) {
        self.recipients = recipients
        self.sample = sample
        self.answer = answer
    }

    var primary: AIRecipient? { recipients.first { !$0.isFallback } ?? recipients.first }
    var fallbacks: [AIRecipient] { recipients.filter(\.isFallback) }
    /// Providers this chat is switching to (a model change that takes effect on the next message).
    var switching: [AIRecipient] { Array(recipients.filter { !$0.isFallback }.dropFirst()) }

    /// "Anthropic", "Anthropic and OpenRouter", "Anthropic, OpenRouter and DeepSeek".
    var namesSentence: String { AIConsent.list(recipients.map(\.name)) }

    func resolve(_ allowed: Bool) {
        let answer = self.answer
        self.answer = nil
        answer?(allowed)
    }
    var isOpen: Bool { answer != nil }
}

@MainActor @Observable
final class AIConsent {
    static let shared = AIConsent()

    nonisolated static let key = "hm.aiConsent.providers"
    nonisolated static let sampleKey = "hm.aiConsent.sampleProviders"
    /// The sign-in notice. Withdrawing in Settings clears it too, so the next sign-in shows it again.
    nonisolated static let signInKey = "hm.dataConsent"

    /// Shows a request on screen and returns true if it could. The app installs this at launch.
    @ObservationIgnored var presenter: ((AIConsentRequest) -> Bool)?
    private(set) var pending: AIConsentRequest?
    /// Bumped on every grant or withdrawal so Settings redraws.
    private(set) var revision = 0
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    // MARK: Stored answers

    func allowed(sample: Bool) -> Set<String> {
        Set(defaults.stringArray(forKey: sample ? Self.sampleKey : Self.key) ?? [])
    }

    /// The recipients this person has not allowed yet.
    func missing(_ recipients: [AIRecipient], sample: Bool) -> [AIRecipient] {
        let granted = allowed(sample: sample)
        return recipients.filter { !granted.contains($0.slug) }
    }

    func grant(_ recipients: [AIRecipient], sample: Bool) {
        let key = sample ? Self.sampleKey : Self.key
        let merged = allowed(sample: sample).union(recipients.map(\.slug))
        defaults.set(merged.sorted(), forKey: key)
        revision += 1
    }

    /// Settings > Privacy: forget every yes, real and sample, and the sign-in notice.
    func withdrawAll() {
        defaults.removeObject(forKey: Self.key)
        defaults.removeObject(forKey: Self.sampleKey)
        defaults.set(false, forKey: Self.signInKey)
        revision += 1
    }

    /// Display names of the providers allowed for real use, for Settings. Unknown is left out.
    func allowedNames(catalog: ModelCatalog?) -> [String] {
        allowed(sample: false).filter { $0 != AIRecipient.unknownSlug }
            .map { Self.displayName($0, catalog: catalog) }.sorted()
    }

    // MARK: Asking

    /// True when every recipient is allowed, asking first if needed. False when the person says no,
    /// when another question is already open, or when there is no screen to ask on.
    func request(_ recipients: [AIRecipient], sample: Bool) async -> Bool {
        let missing = missing(recipients, sample: sample)
        if missing.isEmpty { return true }
        if let pending, pending.isOpen { return false }
        guard let presenter else { return false }
        return await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            let request = AIConsentRequest(recipients: recipients, sample: sample) { [weak self] allowed in
                if allowed { self?.grant(recipients, sample: sample) }
                self?.pending = nil
                done.resume(returning: allowed)
            }
            pending = request
            if !presenter(request) { request.resolve(false) }
        }
    }

    // MARK: Who receives it

    /// The chat's provider first, then any it is switching to (`also`), then its fallbacks, each once,
    /// named as Hermes names them.
    nonisolated static func recipients(primary: String?, also: [String] = [], fallbacks: [String],
                                       catalog: ModelCatalog?) -> [AIRecipient] {
        var seen = Set<String>()
        var out: [AIRecipient] = []
        let main = primary.flatMap(clean) ?? catalog?.provider.flatMap(clean)
        if let main {
            seen.insert(main)
            out.append(AIRecipient(slug: main, name: displayName(main, catalog: catalog), isFallback: false))
        } else {
            out.append(AIRecipient(slug: AIRecipient.unknownSlug, name: "the AI provider set up in Hermes", isFallback: false))
        }
        for slug in also.compactMap(clean) where seen.insert(slug).inserted {
            out.append(AIRecipient(slug: slug, name: displayName(slug, catalog: catalog), isFallback: false))
        }
        for slug in fallbacks.compactMap(clean) where seen.insert(slug).inserted {
            out.append(AIRecipient(slug: slug, name: displayName(slug, catalog: catalog), isFallback: true))
        }
        return out
    }

    nonisolated private static func clean(_ slug: String) -> String? {
        let s = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    /// Hermes's own name for the provider when the catalog has it, else a known company name, else the slug.
    nonisolated static func displayName(_ slug: String, catalog: ModelCatalog?) -> String {
        if let name = catalog?.provider(slug: slug)?.name, !name.isEmpty, name != slug { return name }
        let s = slug.lowercased()
        let known: [(String, String)] = [
            ("anthropic", "Anthropic"), ("claude", "Anthropic"), ("openrouter", "OpenRouter"),
            ("openai", "OpenAI"), ("codex", "OpenAI"), ("azure", "Microsoft Azure OpenAI"),
            ("gemini", "Google"), ("google", "Google"), ("vertex", "Google"), ("nous", "Nous Research"),
            ("deepseek", "DeepSeek"), ("xai", "xAI"), ("grok", "xAI"), ("mistral", "Mistral AI"),
            ("groq", "Groq"), ("together", "Together AI"), ("fireworks", "Fireworks AI"),
            ("copilot", "GitHub Copilot"), ("bedrock", "Amazon Bedrock"), ("moonshot", "Moonshot AI"),
            ("kimi", "Moonshot AI"), ("qwen", "Alibaba Cloud"), ("dashscope", "Alibaba Cloud"),
            ("zai", "Z.ai"), ("glm", "Z.ai"), ("minimax", "MiniMax"), ("venice", "Venice AI"),
            ("cerebras", "Cerebras"), ("perplexity", "Perplexity"), ("cohere", "Cohere"),
            ("huggingface", "Hugging Face"), ("ollama", "Ollama"), ("lmstudio", "LM Studio"),
        ]
        if let hit = known.first(where: { s == $0.0 || s.hasPrefix($0.0 + "-") || s.hasPrefix($0.0 + "_") || s.contains($0.0) }) {
            return hit.1
        }
        return slug
    }

    nonisolated static func list(_ names: [String]) -> String {
        var unique: [String] = []
        for n in names where !unique.contains(n) { unique.append(n) }
        switch unique.count {
        case 0: return "the AI provider set up in Hermes"
        case 1: return unique[0]
        case 2: return "\(unique[0]) and \(unique[1])"
        default: return unique.dropLast().joined(separator: ", ") + " and " + unique.last!
        }
    }

    /// Shown in the chat when the person said no or could not be asked. Their words stay in the composer.
    nonisolated static func notSentText(_ recipients: [AIRecipient]) -> String {
        "Not sent. Prometheus asks before your messages go to \(list(recipients.map(\.name))). Tap Send to choose again."
    }
}
