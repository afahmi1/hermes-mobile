# Answer-engine and off-store drafts (not published)

Drafts for Zayd to review. Nothing here is posted or committed.

1. `llms.txt`: put at the root of any site for Prometheus (or the repo root) so answer engines get one clean entity statement.
2. `software-application.jsonld`: paste into a `<script type="application/ld+json">` on a landing page, together with
   the Smart App Banner tag `<meta name="apple-itunes-app" content="app-id=6838232599">`.
3. README edits to make once 1.0.3 is live (the store name changes):
   - "On the App Store as **Prometheus: Fire from the Gods**" becomes "On the App Store as **Prometheus: AI Agent Remote**".
   - Add a campaign token to every App Store link so App Analytics shows which surface sent installs:
     `https://apps.apple.com/app/apple-store/id6838232599?pt=<PROVIDER_ID>&ct=github-readme`
     (provider ID: App Store Connect > Apps > App Analytics > Campaigns > Generate Campaign Link).
   - Use `ct=hermes-discord`, `ct=reddit`, `ct=x` for links in posts.
4. GitHub repo "About": add a homepage (the App Store link) and topics: `hermes-agent`, `ios`, `swiftui`,
   `ai-agent`, `self-hosted`, `llm`, `mcp`, `iphone-app`. Today the repo has no homepage set.
5. Ask Nous Research to list Prometheus in the Hermes Agent README or docs under clients. That one link is the
   strongest answer-engine signal available, since people ask assistants "is there an iPhone app for Hermes Agent".
