import Foundation

/// A bridge can list a turn as running after that turn's own history says it ended (seen on build 91 with a
/// build 89 bridge: `/m/turns` said `done: false` while the event checkpoint carried `run.completed`). The chat
/// must follow such a turn at most once, or it flips between replying and idle several times a second.
@main struct SettledRunsTests {
    static func main() {
        let chat = "local-chat", other = "local-other"
        let stale = LiveTurn(turnId: "turn_stale", profile: "default", sessionId: chat, done: false)
        var settled = SettledRuns()

        // Before the run has ended here, a running turn in this chat is followed.
        precondition(settled.resumable([stale], session: chat, profile: "default")?.turnId == "turn_stale")

        // Once its outcome arrived, the same id is never followed again, however the bridge lists it.
        settled.settle("turn_stale")
        precondition(settled.resumable([stale], session: chat, profile: "default") == nil)

        // A different, genuinely new turn in the same chat is still followed.
        let next = LiveTurn(turnId: "turn_next", profile: "default", sessionId: chat, done: false)
        precondition(settled.resumable([stale, next], session: chat, profile: "default")?.turnId == "turn_next")

        // Other chats, other bots and finished turns never match.
        let elsewhere = LiveTurn(turnId: "turn_other", profile: "default", sessionId: other, done: false)
        let otherBot = LiveTurn(turnId: "turn_bot", profile: "coder", sessionId: chat, done: false)
        let finished = LiveTurn(turnId: "turn_done", profile: "default", sessionId: chat, done: true)
        precondition(settled.resumable([elsewhere, otherBot, finished], session: chat, profile: "default") == nil)

        // Settling twice keeps one entry; the memory is bounded and forgets the oldest first.
        settled.settle("turn_stale")
        for i in 0..<SettledRuns.limit { settled.settle("turn_\(i)") }
        precondition(!settled.contains("turn_stale"))
        precondition(settled.contains("turn_\(SettledRuns.limit - 1)") && settled.contains("turn_0"))

        print("A settled run is never followed again; new runs, other chats and the size bound behave")
    }
}
