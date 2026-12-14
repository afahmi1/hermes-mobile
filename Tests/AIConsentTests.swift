import Foundation

/// App Review 5.1.1(i) and 5.1.2(i): chat content reaches an AI provider only after the person allowed that
/// provider by name. These pin who is named, what is remembered, and that every doubtful case sends nothing.
@main struct AIConsentTests {
    @MainActor static func main() async {
        let defaults = UserDefaults(suiteName: "AIConsentTests-\(UUID().uuidString)")!
        let consent = AIConsent(defaults: defaults)
        let catalog = try! JSONDecoder().decode(ModelCatalog.self, from: Data("""
        {"model": "claude-opus-5-5", "provider": "anthropic", "providers": [
          {"slug": "anthropic", "name": "Anthropic", "authenticated": true, "models": ["claude-opus-5-5"]},
          {"slug": "openrouter", "name": "OpenRouter", "authenticated": true, "models": ["x"]}]}
        """.utf8))

        // Named the way Hermes names them; the chat's provider first, fallbacks after, each once.
        let both = AIConsent.recipients(primary: "anthropic", fallbacks: ["openrouter", "anthropic", "openrouter"], catalog: catalog)
        precondition(both.map(\.slug) == ["anthropic", "openrouter"])
        precondition(both.map(\.name) == ["Anthropic", "OpenRouter"])
        precondition(!both[0].isFallback && both[1].isFallback)

        // A chat switching providers names both: the current one and the one the switch moves it to.
        let switching = AIConsent.recipients(primary: "anthropic", also: ["deepseek", "anthropic"], fallbacks: ["deepseek"], catalog: catalog)
        precondition(switching.map(\.slug) == ["anthropic", "deepseek"] && !switching[1].isFallback)

        // No chat or bot provider: the gateway's current default. Nothing at all: a generic, unknown recipient.
        precondition(AIConsent.recipients(primary: nil, fallbacks: [], catalog: catalog).map(\.slug) == ["anthropic"])
        precondition(AIConsent.recipients(primary: "  ", fallbacks: [], catalog: nil).first?.isUnknown == true)

        // Without a catalog, well-known slugs still get the company's name; anything else shows its slug.
        precondition(AIConsent.displayName("openai-codex", catalog: nil) == "OpenAI")
        precondition(AIConsent.displayName("google-gemini", catalog: nil) == "Google")
        precondition(AIConsent.displayName("deepseek", catalog: nil) == "DeepSeek")
        precondition(AIConsent.displayName("acme-llm", catalog: nil) == "acme-llm")
        precondition(AIConsent.list(["Anthropic", "OpenRouter", "DeepSeek"]) == "Anthropic, OpenRouter and DeepSeek")

        // Fails closed: with no screen to ask on, nothing is allowed and nothing is remembered.
        let r1 = await consent.request(both, sample: false)
        precondition(r1 == false)
        precondition(consent.allowed(sample: false).isEmpty)

        // Don't Allow: nothing remembered, asked again next time.
        var asked = 0
        consent.presenter = { request in asked += 1; request.resolve(false); return true }
        let r2 = await consent.request(both, sample: false)
        precondition(r2 == false)
        precondition(asked == 1 && consent.missing(both, sample: false).count == 2)

        // A presenter that cannot show the question counts as a no.
        consent.presenter = { _ in false }
        let r3 = await consent.request(both, sample: false)
        precondition(r3 == false)
        precondition(consent.pending == nil)

        // Allow: remembered per provider; later sends to the same providers are not asked again.
        consent.presenter = { request in
            asked += 1
            precondition(request.namesSentence == "Anthropic and OpenRouter")
            request.resolve(true)
            request.resolve(false)  // a second answer is ignored
            return true
        }
        let r4 = await consent.request(both, sample: false)
        precondition(r4)
        precondition(asked == 2 && consent.allowed(sample: false) == ["anthropic", "openrouter"])
        let r5 = await consent.request(both, sample: false)
        precondition(r5 && asked == 2)

        // Switching the chat to a provider not yet allowed asks again, by its name.
        let deepseek = AIConsent.recipients(primary: "deepseek", fallbacks: [], catalog: catalog)
        precondition(consent.missing(deepseek, sample: false).map(\.name) == ["DeepSeek"])

        // Sample Mode keeps separate answers: a sample yes never allows a real gateway.
        consent.presenter = { request in request.resolve(true); return true }
        let r6 = await consent.request(deepseek, sample: true)
        precondition(r6)
        precondition(consent.allowed(sample: true) == ["deepseek"] && !consent.allowed(sample: false).contains("deepseek"))

        // While one question is open, another send does not stack a second sheet.
        var held: AIConsentRequest?
        consent.presenter = { request in held = request; return true }
        let first = Task { await consent.request(deepseek, sample: false) }
        while held == nil { await Task.yield() }
        let r7 = await consent.request(deepseek, sample: false)
        precondition(r7 == false)
        held?.resolve(true)
        let r8 = await first.value
        precondition(r8)

        // Withdraw forgets every provider, real and sample, and the sign-in notice.
        defaults.set(true, forKey: AIConsent.signInKey)
        consent.withdrawAll()
        precondition(consent.allowed(sample: false).isEmpty && consent.allowed(sample: true).isEmpty)
        precondition(defaults.bool(forKey: AIConsent.signInKey) == false)

        // The refusal message names who would have received it and keeps the person's words.
        precondition(AIConsent.notSentText(both).contains("Anthropic and OpenRouter"))

        print("AI sharing asks by provider name, remembers yes per provider, keeps Sample Mode apart, and fails closed")
    }
}
