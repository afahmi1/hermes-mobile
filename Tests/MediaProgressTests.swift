import Foundation

// The Mac reports "Preparing video: transcript 40%" while it digests a video before sending it. Those labels
// replace the working row's text; they are not the agent's thinking, so they never go into the thinking log.
@main
struct MediaProgressTests {
    static func main() {
        let progress = RunEvent(seq: 3, name: "status", raw: ["event": "status", "text": "Preparing video: transcript 40%",
                                                               "progress": true])
        precondition(progress.isProgress, "a progress label must be recognised")
        let plain = RunEvent(seq: 4, name: "status", raw: ["event": "status", "text": "Reconnecting to Hermes…"])
        precondition(!plain.isProgress, "an ordinary status still belongs in the thinking log")
        let notStatus = RunEvent(seq: 5, name: "message.delta", raw: ["delta": "hi", "progress": true])
        precondition(!notStatus.isProgress, "only status events are progress labels")
        let stringFlag = RunEvent(seq: 6, name: "status", raw: ["text": "x", "progress": "true"])
        precondition(!stringFlag.isProgress, "the flag is a JSON boolean")
        print("MediaProgressTests passed")
    }
}
