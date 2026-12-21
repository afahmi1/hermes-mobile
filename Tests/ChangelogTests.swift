import Foundation

/// What's new shows once per newer build, never again on its own, and a fresh install starts caught up.
@main
struct ChangelogTests {
    @MainActor static func main() {
        let d = UserDefaults(suiteName: "whatsnew-test-\(UUID().uuidString)")!
        // Fresh install, not signed in: nothing shows, and it's caught up.
        precondition(!WhatsNew.takeDue(build: 43, defaults: d))
        precondition(!WhatsNew.takeDue(build: 43, defaults: d), "never twice")
        // A newer build with its own list shows exactly once.
        let top = WhatsNew.releases.first!.build
        precondition(WhatsNew.takeDue(build: top + 0, defaults: d) == (top > 43))
        d.set(39, forKey: WhatsNew.seenKey)
        precondition(WhatsNew.takeDue(build: 42, defaults: d), "newer list shows")
        for _ in 0..<5 { precondition(!WhatsNew.takeDue(build: 42, defaults: d), "backing out of a chat must not reopen it") }
        // A build without its own list uses the newest before it, and doesn't reshow it. (Written at build 43 as
        // `forBuild: 99`, then the far future; build 100 has a list, so the check names the next build instead.)
        precondition(WhatsNew.newest(forBuild: top + 1) == top)
        precondition(WhatsNew.newest(forBuild: 93) == 92, "a gap between releases takes the one before it")
        precondition(!WhatsNew.takeDue(build: 42, defaults: d))
        // Upgrading from before the changelog, already signed in: one look.
        let u = UserDefaults(suiteName: "whatsnew-test-\(UUID().uuidString)")!
        u.set("https://mac.example", forKey: "server")
        precondition(WhatsNew.takeDue(build: 43, defaults: u))
        precondition(!WhatsNew.takeDue(build: 43, defaults: u))
        // Releases newest first, one short line each.
        precondition(WhatsNew.releases.map(\.build) == WhatsNew.releases.map(\.build).sorted(by: >))
        precondition(WhatsNew.releases.allSatisfy { $0.items.allSatisfy { $0.text.count <= 64 } }, "keep each line short")
        // A repair is listed as a fix, not dressed up as a feature (lesson from builds 58 to 62).
        for r in WhatsNew.releases where r.build >= 63 {
            for item in r.items where item.readsLikeRepair && !item.isFix {
                preconditionFailure("Build \(r.build): \"\(item.text)\" reads like a repair; list it with .fix(...)")
            }
        }
        print("What's new shows once per build, never on back-navigation, changelog ordered and short")
    }
}
